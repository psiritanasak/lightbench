import AppKit
import SwiftUI

struct ContentView: View {
    /// The Editor's HDR preview switch (Preferences > Editor). The same `UserDefaults` key `AppPreferences.hdrPreview` writes, so a change in
    /// the Preferences window reaches the open Editor at once.
    @AppStorage(AppPreferences.Key.hdrPreview) private var hdrPreviewOn = false
    /// Owned by `PhotoAppApp`, not this view — lifted there so the Edit
    /// menu's `.commands { CommandGroup(replacing: .undoRedo) }` (a
    /// Scene-level construct) can act on the SAME document instance the
    /// toolbar's Undo/Redo buttons already do.
    @ObservedObject var document: ImageDocumentModel

    /// Phase 4 slice 1: catalog DB + basic folder import. Owned by
    /// `PhotoAppApp` for the same reason `document` is — a single shared
    /// instance, ready for later Phase 4 slices (thumbnail grid, etc.) to
    /// also observe.
    @ObservedObject var catalog: CatalogModel

    /// Owns "Copy Settings"/"Paste Settings" (a Lightroom-style Copy/Paste
    /// Edit Settings across a Library multi-selection). Owned by
    /// `PhotoAppApp`, not this view — same reasoning as `document`/
    /// `catalog`: the Photo menu's own ⇧⌘C/⇧⌘V (a Scene-level construct)
    /// needs to act on the SAME instance the toolbar buttons below do.
    @ObservedObject var pasteModel: PasteSettingsModel

    /// The Library's "Rename Files…" sheet and "Undo Rename". Owned by `PhotoAppApp` (its Photo-menu
    /// items must reach the same instance); those items only set `renameModel.request`, which this
    /// view performs below because only it can see the selection and the Export/Enhance state.
    @ObservedObject var renameModel: RenameModel
    /// The culling pass (owned by `PhotoAppApp`: the Photo menu starts it and routes ⌘Z to it). While it is active the window shows
    /// `CullView` instead of the Library or the Editor.
    @ObservedObject var cull: CullModel
    /// The View menu's link to this view (owned by `PhotoAppApp`). A plain `let`: only `EditorViewBridgeModifier` observes it.
    let bridge: EditorViewBridge

    /// What batch rename must re-check at APPLY and UNDO time (see `RenameModel`): a load in flight,
    /// a running Export/Enhance, or an open paste confirmation makes renaming unsafe right now.
    private var renameProviders: RenameProviders { providers(includingTrash: true) }

    /// The same checks for Move to Trash, which must not count ITS OWN busy flag (it would refuse its own run).
    private var trashProviders: RenameProviders { providers(includingTrash: false) }

    /// The same checks for Copy Photos into Library…, which must not count ITS OWN busy flag (it would refuse its own run).
    private var importCopyProviders: RenameProviders { providers(includingTrash: true, includingImportCopy: false) }

    /// The same checks for Tether…, which must not count ITS OWN busy flag.
    private var tetherProviders: RenameProviders { providers(includingTrash: true, includingTether: false) }

    /// The same checks for Relocate Folder…, which must not count ITS OWN busy flag.
    private var relocateFolderProviders: RenameProviders { providers(includingTrash: true, includingRelocateFolder: false) }

    private func providers(includingTrash: Bool, includingImportCopy: Bool = true, includingTether: Bool = true, includingRelocateFolder: Bool = true) -> RenameProviders {
        RenameProviders(
            openPhotoPath: { document.currentURL?.path },
            busyReason: {
                RenameBusyState(
                    isLoadInFlight: document.isLoadInFlight,
                    isExporting: exportModel.isExporting,
                    isExportSheetOpen: exportModel.isPresentingOptions,
                    isEnhancing: enhanceModel.isEnhancing,
                    isImporting: catalog.isImporting,
                    hasPendingPaste: pasteModel.pendingTargets != nil,
                    hasModalPanel: NSApp.modalWindow != nil,
                    isToolScanRunning: catalog.faces.isWorking || catalog.duplicates.isScanning || catalog.autoStack.isWorking,
                    isMerging: catalog.mergeBusy,
                    isXMPBusy: catalog.xmpBusy,
                    isBackupBusy: catalog.backupBusy,
                    isCatalogRepairBusy: catalog.catalogRepairBusy,
                    isTrashBusy: includingTrash && catalog.trashBusy,
                    isImportCopyBusy: includingImportCopy && catalog.importCopyBusy,
                    isTetherBusy: includingTether && catalog.tetherBusy,
                    isRelocateFolderBusy: includingRelocateFolder && catalog.relocateFolderBusy
                ).reason
            }
        )
    }

    /// Phase 5 slice 1: batch export. Scoped to this view (not lifted to
    /// `PhotoAppApp`) — unlike `document`/`catalog`, nothing outside this
    /// view (no Scene-level command, no other view) needs to observe it.
    @StateObject private var exportModel = ExportModel()
    /// The open photo's catalog row (rating / flag / label) for the bar under the photo and the editor's rating keys.
    @StateObject private var editorMeta = EditorPhotoMeta()
    /// The Editor's Info popover (title / caption / creator / copyright of the open photo); see `EditorInfoModel`.
    @StateObject private var editorInfo = EditorInfoModel()
    @StateObject private var editorKeywords = EditorKeywordsModel()

    /// Enhance/Super Resolution. Same scoping reasoning as `exportModel`
    /// — v1 deliberately has no Photo-menu item (unlike `pasteModel`'s
    /// ⇧⌘C/⇧⌘V, a Scene-level construct), so nothing outside this view
    /// needs to observe it.
    @StateObject private var enhanceModel = EnhanceModel()

    /// What "Export…" actually exports. A pure refinement on top of the
    /// existing filtered set: if 1+ photos are checked in the grid,
    /// export ONLY those (overriding whatever Collection/Folder is
    /// active in the sidebar); with nothing checked, behaves exactly as
    /// before this feature existed — the current filtered set.
    private var photosToExport: [Photo] {
        // `smartCollectionSourcePhotos`, not `photos`: while a smart collection is selected `photos` is the WHOLE
        // catalog and exporting "the current set" would export every photo.
        guard !catalog.selectedPhotoIDs.isEmpty else { return catalog.smartCollectionSourcePhotos }
        return catalog.photos.filter { catalog.isSelected($0) }
    }

    /// What "Add to Collection" actually acts on — the same
    /// currently-displayed-and-selected intersection
    /// `CatalogModel.addSelectedPhotos` itself computes internally, so the
    /// menu can't be left enabled for a selection that would silently do
    /// nothing (e.g. a photo toggled out of the collection being viewed,
    /// which stays selected — see that method's own doc comment). Forwards
    /// to `CatalogModel.selectedPhotos`, so a planned batch-paste feature's
    /// own Scene-level shortcut (which has no access to this private
    /// property) can share the exact same filter.
    private var selectedPhotosVisibleInGrid: [Photo] {
        catalog.selectedPhotos
    }

    /// The confirmed paste (moved out of the old confirmation dialog's button; every race guard is unchanged).
    private func confirmPaste(_ targets: [Photo]) {
            // Reviewer-caught (2 rounds on this exact race): the
            // `isLoadInFlight` guard on REQUESTING a paste (the
            // toolbar button/menu item's own `.disabled`) isn't
            // enough alone — the confirmation dialog can stay open
            // across a load that starts AFTER the request (⇧⌘V
            // isn't Library-scoped, so a user can open it, then
            // press ⌘→ to start opening a different photo, then
            // confirm). Re-check here too, at the moment of the
            // actual, mostly-irreversible write.
            guard pasteModel.pendingTargets != nil else { return } // a second Return during the sheet's dismiss animation
            guard !document.isLoadInFlight, !renameModel.isWorking else {
                pasteModel.pendingTargets = nil // close the sheet first (the alert sits under it), as the old dialog closed itself
                pasteModel.feedback = .error(PasteSettingsModel.feedbackTitle, "A photo is still loading or being renamed — try Paste Settings again in a moment.")
                return
            }
            // Captured ONCE, synchronously, in the same step as
            // the guard above — `openPhotoPath` must name the
            // photo this exact confirm is acting on.
            let openPhotoPath = document.currentEditKey // an edit key (see PasteSettingsPlan.make)
            pasteModel.performPaste(
                onto: targets,
                openPhotoPath: openPhotoPath,
                // Reviewer-caught, a THIRD round on this race: by
                // the time this runs, no load was in flight (the
                // guard above just confirmed it) — but
                // `performPaste`'s OWN folder-access pre-flight
                // can show `NSOpenPanel`, which pumps the AppKit
                // modal run loop and CAN let a NEW load start
                // during it (e.g. a Photo-menu shortcut firing
                // while the panel is up), not merely let an
                // already-in-flight one resume. `performPaste`
                // checks this ONCE, right after its own pre-flight
                // and before any write, aborting the whole batch
                // if it fails rather than risk writing over a
                // target that just became "the open photo" (or
                // vice versa) mid-batch.
                canProceed: {
                    !document.isLoadInFlight && !renameModel.isWorking
                        && document.currentEditKey == openPhotoPath
                },
                applyToOpenPhoto: { source in
                    // Cheap backstop, not the primary guard (that's
                    // `canProceed` above) — re-verified once more
                    // at the point of actually applying the paste.
                    guard document.currentEditKey == openPhotoPath else { return .skipped }
                    return document.pasteSettings(source, groups: pasteModel.syncGroups)
                },
                onSidecarWritten: { catalog.invalidateThumbnail(for: $0) },
                clearDeclinedFolder: { document.clearDeclinedFolder($0) }
            )
    }

    /// Kept as a small helper, not inlined into the `.confirmationDialog`
    /// closure below — this file's own `mainContent`/`body` have hit a
    /// real Swift type-checker scaling limit before from too much packed
    /// into one `@ViewBuilder` closure; string interpolation this size
    /// stays out of that closure on principle, not because it's strictly
    /// required here.

    /// Phase 4 slice 2: toggles the main window between the single-photo
    /// Editor (the existing `HSplitView`, unchanged) and the Library
    /// thumbnail grid. Presentation-only — switching back to the Editor
    /// leaves whatever photo was already loaded exactly as it was. Owned by
    /// `PhotoAppApp` rather than this view (it was `@State` here until the
    /// Photo menu's ⌘←/⌘→ commands needed to disable while the grid is up);
    /// everything below uses it exactly as before, through the binding.
    @Binding var showLibrary: Bool

    /// Which top-level editing tool is active — Apple Photos-style tool switcher (now the right-hand rail).
    /// Selecting `.crop` IS entering crop-editing mode (see `isCroppingActive`
    /// below); there's no separate in-sidebar toggle anymore.
    @State private var selectedTab: EditorTab = .adjust

    /// IMPROVEMENTS.md D1(b): whether the bottom filmstrip (browsing
    /// between photos without leaving the Editor) is shown. Presentation-
    /// only, defaults on to match Lightroom/Photos' own default.
    @State private var isFilmstripVisible = true
    @State private var isInfoPanelVisible = AppPreferences.shared.libraryInfoPanelVisible
    /// The toolbar's History popover (`HistoryPopoverView`). Dismissed on a photo switch, in Library mode and on the Crop tab.
    @State private var isHistoryPresented = false

    /// Tracks the image pane's actual on-screen size (from the
    /// `GeometryReader` in `body`), so `fitRect` can be computed from
    /// OUTSIDE that scope too — specifically, the aspect-ratio picker's
    /// action (in the sidebar, a sibling of the image pane in the
    /// `HSplitView`) needs it to snap the crop rect immediately on
    /// selection. `.zero` until the first layout pass.
    @State private var containerSize: CGSize = .zero

    /// Which aspect-ratio preset is locked for the crop rectangle.
    /// Presentation-only, same reasoning as `selectedTab` — a lock only
    /// changes how `CropOverlayView`'s drag handles behave; the final crop
    /// is still just the same four `cropInset*` fields.
    @State private var selectedAspect: CropAspectPreset = .freeform

    /// Captured when `.custom` is selected: the crop rect's ratio AT THAT
    /// MOMENT, then held fixed — see `CropAspectPreset.custom`.
    @State private var customAspectRatio: Double?

    /// Whether the crop overlay is active. Derived from `selectedTab`
    /// rather than its own state — the Crop TAB being selected IS crop
    /// mode now (matching Apple Photos: no separate toggle). Kept as a
    /// named computed property, not inlined at each call site, since it
    /// reads more clearly at each of its several use sites below.
    private var isCroppingActive: Bool { selectedTab == .crop }

    /// Whether scroll-to-zoom/click-drag-to-pan are currently armable.
    /// Compare being active does NOT block zoom (the whole point is being
    /// able to zoom in while comparing) — only the overlay-owning
    /// point-interaction/crop/mask modes do, since their overlays are
    /// positioned against `currentFitRect` assuming no zoom/pan is active.
    /// The Remove tool (Place Spots / a selected spot) is the exception: its overlays are positioned against
    /// `ZoomPanGeometry.displayedRect`, so zoom stays available there. So is the Crop tab (zoom while cropping, `CropZoomRules`: the
    /// crop overlay follows `displayedRect` too; not checked on screen).
    /// Phase 7 slice 3 Session A briefly narrowed this to a `.radial`-only
    /// variant of this check (a since-deleted `isEditingRadialMask`
    /// property — don't grep for it, it's gone), since the Linear mask had
    /// no overlay yet — that carve-out is gone now that
    /// `LinearMaskOverlayView` exists (Session B) and is ALSO positioned
    /// against `currentFitRect` with the same no-zoom/pan assumption, so
    /// both kinds share this one kind-agnostic gate again.
    private var canZoom: Bool {
        // `!isPaintingBrush` is currently implied by `!isEditingOverlayMask`
        // (the painted mask is always also the selected one — see
        // `isPaintingBrush`'s own doc comment) but spelled out explicitly
        // rather than relied on, matching this property's own documented
        // history of NOT assuming one mode implies another (Session A's
        // now-deleted `isEditingRadialMask` carve-out was exactly that kind
        // of implicit coupling). Phase 7 slice 5: `isEditingMask` narrowed
        // to `isEditingOverlayMask` here — a mask kind with no on-image
        // overlay (`.luminanceRange`) has no reason to block zoom/pan,
        // since this restriction exists ONLY because an overlay is
        // positioned against an un-zoomed `currentFitRect`.
        // Phase 7 slice 5 (second half): `!isPickingColorRange` is its own
        // term, NOT routed through `isEditingOverlayMask` — different
        // concern: `hasOnImageOverlay(.colorRange)` is `false` (nothing to
        // draw), but the eyedropper TAP's own `location -> image fraction`
        // math still assumes an un-zoomed `currentFitRect`, same as the WB
        // eyedropper's own capture layer. `!isPickingPointColor` is the
        // exact same term, one kind later (Point Color Slice B) — same
        // reasoning, same un-zoomed assumption in its own tap-capture layer.
        document.currentImage != nil
            && (!isCroppingActive || CropZoomRules.canZoomWhileCropping(
                isPickingWhiteBalance: isPickingWhiteBalance, isPlacingRedEye: isPlacingRedEyeCorrections, compareIsSplit: compareMode == .split))
            && !isPickingWhiteBalance
            && !isPlacingRedEyeCorrections && !isEditingOverlayMask && !isPaintingBrush && !isPickingColorRange
            && !isPickingPointColor && !isPickingSubject && !isTargetedArmed
    }

    /// Spot removal: whether a spot is selected on the Retouch tab at identity geometry — the only
    /// state in which its on-image circles are drawn. Resolved against the LIVE array (Undo/Revert can delete the
    /// selected spot without passing through any disarm site). Unlike the other overlays it does NOT block zoom/pan: the spot
    /// overlays are positioned against `ZoomPanGeometry.displayedRect` (the zoomed, panned picture), and panning is Space + drag
    /// while the tool is active (`RetouchZoomRules`).
    private var isEditingRetouchSpot: Bool {
        guard selectedTab == .retouch, !isCroppingActive,
              document.editState.isGeometryAtIdentity,
              let id = adjustPanel.selectedRetouchSpotID else { return false }
        return document.editState.retouchSpots.contains { $0.id == id }
    }

    /// Space is the hand tool on the Crop tab while zoomed in (`CropZoomRules.spaceIsHandTool`).
    private var cropSpaceIsHandTool: Bool {
        CropZoomRules.spaceIsHandTool(cropTabShowing: isCroppingActive, zoomScale: zoomScale)
    }

    /// The Remove tool owns plain pointer drags on the photo (armed, or a spot selected): panning is then Space + drag.
    private var retouchToolActive: Bool {
        RetouchZoomRules.isToolActive(retouchTabShowing: selectedTab == .retouch, isCropping: isCroppingActive,
                                      geometryAtIdentity: document.editState.isGeometryAtIdentity,
                                      isArmed: isPlacingRetouchSpot, hasSelectedSpot: isEditingRetouchSpot)
    }

    /// Whether the Retouch tab's on-image spot layer (every spot as a thin circle, plus the armed capture layer) is up: the
    /// the Retouch tab is showing, no crop, identity geometry, single-image view and no other point tool armed. A pure function of state,
    /// like `isEditingRetouchSpot`.
    private var showsRetouchSpots: Bool {
        selectedTab == .retouch && !isCroppingActive && document.editState.isGeometryAtIdentity
            && compareMode == .off && !isPickingWhiteBalance && !isPlacingRedEyeCorrections && !isPickingColorRange
            && !isPickingPointColor && !isPickingSubject && !isPaintingBrush
    }

    /// Phase 7 slice 2: the mask `adjustPanel.selectedMaskID` currently
    /// editing, RESOLVED against the LIVE array on every read — never
    /// trust `adjustPanel.selectedMaskID` raw. Undo, Revert to Original,
    /// and Apply Preset can all delete the selected mask WITHOUT passing
    /// through any of this file's own disarm sites, which would otherwise
    /// leave the overlay gate / Escape routing stuck pointing at a mask
    /// that no longer exists. Same "compute the truth, don't trust every
    /// call site" shape as `EditState.isEffectivelyIdentity`. Kind-
    /// agnostic — both `.radial` and `.linear` masks now have their own
    /// on-image overlay (`MaskOverlayView`/`LinearMaskOverlayView`), so
    /// there's no longer any call site that needs to narrow this to one
    /// kind (see `canZoom`'s own doc comment for the one that used to).
    private var isEditingMask: Bool {
        guard let id = adjustPanel.selectedMaskID else { return false }
        return document.editState.masks.contains { $0.id == id }
    }

    /// Point Color Slice B: the same "compute the truth, don't trust the
    /// stored id" shape as `isEditingMask` — Undo, Revert to Original, and
    /// Apply Preset can all delete the selected instance WITHOUT passing
    /// through `deletePointColor`, which would otherwise leave
    /// `pointColorPickingID` pointing at an instance that no longer exists.
    private var isPointColorSelected: Bool {
        guard let id = adjustPanel.selectedPointColorID else { return false }
        return document.editState.pointColors.contains { $0.id == id }
    }

    /// Whether `kind` draws an on-image overlay positioned against
    /// `currentFitRect`. Exhaustive on purpose, same reasoning as
    /// `AdjustTabView`'s own copy of this switch (UI knowledge, not
    /// `EditEngine` knowledge — deliberately duplicated rather than
    /// shared, since `EditEngine` stays UI/rendering-API-free).
    private func hasOnImageOverlay(_ kind: MaskKind) -> Bool {
        switch kind {
        case .radial, .linear, .brush: return true
        // `.colorRange`: a one-shot eyedropper tap is not a persistent
        // draggable shape — `isEditingOverlayMask` (which this feeds) is
        // NOT the gate for the pick capture layer, `colorPickingMaskID`
        // is (see `pointAndZoomOverlays`'s own new branch).
        case .luminanceRange, .colorRange, .subject, .depthRange: return false
        }
    }

    /// Phase 7 slice 5: `isEditingMask`, narrowed to kinds that actually
    /// own an on-image overlay. THIS — not `isEditingMask` — is what
    /// should block zoom/pan or claim keyboard focus: those restrictions
    /// exist only because an overlay is positioned against an un-zoomed
    /// `currentFitRect`, so a kind with no overlay (`.luminanceRange`) has
    /// no reason to pay them. `isEditingMask` itself is UNCHANGED and
    /// keeps its existing jobs (the `brushPaintingMaskID` safety net
    /// below is about the selected mask's mere existence, not about an
    /// overlay) — but reviewer-caught: Escape's own key handler still
    /// KEYS OFF `isEditingMask` unconditionally, it just isn't
    /// GUARANTEED REACHABLE for `.luminanceRange` the way it is for an
    /// overlay kind, since `select(_:)` no longer grabs image-pane focus
    /// for it and the rising-edge `.onChange(of: selectedMaskID)` focus
    /// grab is now gated to `hasOnImageOverlay`. Harmless for this kind
    /// specifically (deselecting a `.luminanceRange` mask blocks nothing
    /// now that `canZoom` is itself kind-aware, unlike an overlay kind
    /// where losing Escape would strand the user mid-drag) — but Escape
    /// is not unconditionally reachable the way this comment used to
    /// imply.
    private var isEditingOverlayMask: Bool {
        guard let id = adjustPanel.selectedMaskID,
              let mask = document.editState.masks.first(where: { $0.id == id })
        else { return false }
        return hasOnImageOverlay(mask.kind)
    }

    /// The Editor's single armed-interaction-mode value — replaces 5
    /// separate `@State` properties (a bool each for WB/Red-Eye, a `UUID?`
    /// each for brush-painting/Color-Range-picking/Point-Color-picking)
    /// that 6 separate arm sites in `AdjustTabView` used to keep mutually
    /// exclusive by hand. See `EditorInteractionMode`'s own doc comment for
    /// the full history (IMPROVEMENTS.md D14).
    @State private var interactionMode: EditorInteractionMode = .none

    /// The 5 properties below are READ-ONLY projections of `interactionMode`
    /// kept under their original names/types — every existing read site
    /// (`canZoom`, the overlay gates, `.onChange` handlers, the crosshair
    /// tint switch) keeps reading exactly these, unchanged. Only writes
    /// (armed/disarmed transitions) go through `interactionMode` itself now.

    /// Phase 7 slice 4: which mask (if any) currently has live brush-paint
    /// mode armed — `UUID?`, not `Bool` (F4), so the falling-edge cleanup
    /// (`discardUnpaintedBrushMask`, wired via the `.onChange` below) can
    /// name the OLD id even after `AdjustTabView.select`/`beginBrushStroke`
    /// has already repointed `adjustPanel.selectedMaskID`. Always set
    /// TOGETHER with `adjustPanel.selectedMaskID` (`AdjustTabView.addMask`/
    /// `beginBrushStroke` both do), so `isPaintingBrush` implies
    /// `isEditingMask` in practice — see `canZoom`'s own doc comment for
    /// why that implication is still spelled out explicitly there rather
    /// than relied on.
    private var brushPaintingMaskID: UUID? { interactionMode.brushPaintingMaskID }
    private var isPaintingBrush: Bool { brushPaintingMaskID != nil }

    /// Phase 7 slice 5 (second half): which mask (if any) currently has
    /// the Color Range eyedropper armed — `UUID?`, not `Bool`, same F4
    /// reasoning as `brushPaintingMaskID` (a future falling-edge cleanup
    /// would need to name the OLD id). UNLIKE `brushPaintingMaskID`, this
    /// kind has no on-image overlay at all (`hasOnImageOverlay(.colorRange)`
    /// is `false`) — this state exists purely to gate the tap-capture
    /// layer in `pointAndZoomOverlays` and `canZoom`'s own
    /// `isPickingColorRange` term, not to draw anything.
    private var colorPickingMaskID: UUID? { interactionMode.colorPickingMaskID }
    private var isPickingColorRange: Bool { colorPickingMaskID != nil }

    /// Depth Range "Show Selection": a blue tint of what the selected depth mask selects — its window with Invert applied (via
    /// `EditPipeline.depthMaskPreviewImage`; a combine mode is NOT reflected). Positioned where the picture is actually DISPLAYED (zoomed and panned), only
    /// while that mask is the selected one, on the Masks tab, not cropping (`currentFitRect` assumes the un-cropped frame there) and not comparing (the
    /// fit rect would span both halves of a side-by-side, or tint the original half of a split). Its own property: `pointAndZoomOverlays` is near the
    /// type-checker's limit.
    @ViewBuilder private var depthSelectionOverlay: some View {
        if let maskID = adjustPanel.depthSelectionMaskID, adjustPanel.selectedMaskID == maskID, selectedTab == .masks, !isCroppingActive, compareMode == .off,
           document.editState.masks.contains(where: { $0.id == maskID && $0.kind == .depthRange }), let fitRect = currentFitRect {
            SubjectMaskTintOverlay(
                document: document, maskID: maskID,
                fitRect: ZoomPanGeometry.displayedRect(fitRect: fitRect, zoom: zoomScale, pan: panOffset),
                preview: { EditPipeline.depthMaskPreviewImage($0, maskID: $1, source: $2) },
                color: CIColor(red: 0.1, green: 0.45, blue: 1, alpha: 1)
            )
            .id(maskID)
            // Zoomed in, the displayed rect is larger than the pane: clip the tint to the pane (nothing above this view does), like `RetouchSpotsOverlay`.
            .frame(width: containerSize.width, height: containerSize.height)
            .clipped()
            .allowsHitTesting(false)
        }
    }

    /// Click-on-image subject picking: which `.subject` mask is armed. Persistent (stays armed across clicks, like
    /// Red-Eye placement); draws a red tint of the included subjects and gates `canZoom` (its tap/overlay math
    /// assumes an un-zoomed `currentFitRect`).
    private var subjectPickingMaskID: UUID? { interactionMode.subjectPickingMaskID }
    private var isPickingSubject: Bool { subjectPickingMaskID != nil }

    /// Point Color Slice B: which point color instance (if any) currently
    /// has its eyedropper armed — `UUID?`, same F4/`colorPickingMaskID`
    /// reasoning (a falling-edge cleanup needs to name the OLD id). Like
    /// `.colorRange`, this kind has no on-image overlay at all — this state
    /// exists purely to gate the tap-capture layer in `pointAndZoomOverlays`
    /// and `canZoom`'s own `isPickingPointColor` term.
    private var pointColorPickingID: UUID? { interactionMode.pointColorPickingID }
    private var isPickingPointColor: Bool { pointColorPickingID != nil }

    /// Whether a tap on the image should be captured as a WB eyedropper
    /// sample. Its own overlay only exists while this is true AND cropping
    /// is not active (see `body`), so the two point-interactions are
    /// mutually exclusive by construction, not by a shared runtime check.
    private var isPickingWhiteBalance: Bool { interactionMode.isPickingWhiteBalance }

    /// Whether taps on the image should place/remove Red-Eye correction
    /// points. UNLIKE `isPickingWhiteBalance`, placing a point does NOT
    /// auto-disarm this mode — the user will often place several
    /// corrections (both eyes) in one sitting, so it stays armed until
    /// toggled off or the user leaves the Red-Eye tab.
    private var isPlacingRedEyeCorrections: Bool { interactionMode.isPlacingRedEyeCorrections }
    /// The Retouch tab's Place Spots tool is armed (every click on the photo adds a spot).
    private var isPlacingRetouchSpot: Bool { interactionMode.isPlacingRetouchSpot }
    /// The Adjust tab's Targeted adjustment tool is armed (drag up/down on the photo). Gates `canZoom` like every picker: its drag
    /// math assumes the un-zoomed `currentFitRect`.
    private var targetedTool: TargetedTool? { interactionMode.targetedTool }
    private var isTargetedArmed: Bool { targetedTool != nil }

    /// D8 (IMPROVEMENTS.md): the keyboard-driven crosshair's current
    /// position — normalized 0...1, SwiftUI-local/y-DOWN, the SAME
    /// convention `ImageDocumentModel.pickWhiteBalance`/`RedEyePoint`
    /// already use. Shared by WB pick and Red-Eye placement (never both
    /// at once — they're already mutually exclusive by construction, see
    /// `isPickingWhiteBalance`'s own doc comment); meaningless while
    /// neither mode is armed, but kept as one plain property rather than
    /// two mode-specific ones since only one can ever be relevant.
    /// Reset to center whenever either mode newly arms — see the
    /// `.onChange` handlers below — and kept in sync with the MOUSE too
    /// (the WB tap handler and `RedEyeOverlayView`'s `onTap`), the direct
    /// analogue of a real bug D4's reviewer caught: without that sync, a
    /// keypress after a mouse click could silently act on a stale
    /// position instead of where the user just clicked.
    @State private var crosshairPosition = CGPoint(x: 0.5, y: 0.5)
    /// A Targeted drag whose start was refused (neutral pixel, unreadable sample): ignored until the mouse is released.
    @State private var targetedBeginSpent = false
    /// True while the Targeted layer's pointer is down (a `GestureState`, so it also resets when the gesture is cancelled).
    @GestureState private var targetedPressing = false
    /// Whether this layer currently holds a pushed `NSCursor` (every push is paired with exactly one pop).
    @State private var targetedCursorPushed = false

    /// Whether the Targeted drag-capture layer may exist: the tool is armed, its section is open, and nothing that makes the
    /// exact stage-input sampling wrong or ambiguous is on (crop, another armed mode, Compare, non-identity geometry).
    private var targetedLayerActive: Bool {
        isTargetedArmed && targetedSectionOpen && !isCroppingActive && !isPickingWhiteBalance && !isPlacingRedEyeCorrections
            && !isPaintingBrush && !isPickingColorRange && !isPickingPointColor && !isPickingSubject && compareMode == .off
            && document.editState.isGeometryAtIdentity
    }

    /// The armed tool's own section is expanded: its Stop button is only visible then, so collapsing it must disarm
    /// (like Point Color's section-collapse disarm).
    private var targetedSectionOpen: Bool {
        TargetedAdjustmentRules.sectionIsOpen(
            tool: targetedTool,
            curveExpanded: TargetedAdjustmentRules.curveToolButtonVisible(sectionOpen: adjustPanel.editSections.isOpen(.curve), pointModeShown: adjustPanel.curveMode == .point),
            selectiveColorExpanded: adjustPanel.editSections.isOpen(.selectiveColor),
            blackAndWhiteExpanded: adjustPanel.editSections.isOpen(.blackAndWhite))
    }

    /// Pushes/pops the crosshair exactly once per transition (a stray pop would pop someone else's cursor).
    private func setTargetedCursor(_ inside: Bool) {
        if inside, !targetedCursorPushed {
            NSCursor.crosshair.push()
            targetedCursorPushed = true
        } else if !inside, targetedCursorPushed {
            NSCursor.pop()
            targetedCursorPushed = false
        }
    }

    /// D8 (IMPROVEMENTS.md): whether the image pane itself (as opposed to
    /// a sidebar slider, the search field, or nothing) currently holds
    /// keyboard focus — required for `.onKeyPress` below to fire at all.
    /// This is the Editor's FIRST use of `.focusable()`/`.onKeyPress`
    /// anywhere; deliberately not the `NSEvent` scroll-wheel monitor
    /// pattern `MetalImageView` already uses for zoom, since that monitor
    /// fires BEFORE SwiftUI's own focus dispatch — exactly wrong here, it
    /// would steal keystrokes from any focused sidebar `TextField`.
    @FocusState private var isImagePaneFocused: Bool

    /// Compare feature state — Off / Side by Side / Split (before/after).
    /// Presentation-only, same reasoning as `selectedTab`/`selectedAspect`:
    /// `EditState`/`EditPipeline` are untouched, this only controls what
    /// `MetalImageView` is asked to render (see `compareOriginalEditState`
    /// and the `compare:` argument at its call site below). Mutually
    /// exclusive with crop-editing/WB-picking/red-eye-placement — see the
    /// toolbar `Menu`'s `.disabled(...)` and the `.onChange` handlers below.
    @State private var compareMode: CompareViewMode = .off
    /// Only meaningful while `compareMode == .split`.
    @State private var splitOrientation: SplitOrientation = .vertical
    /// The Split divider's position, 0...1, driven by `CompareDividerOverlay`.
    @State private var splitPosition: Double = 0.5

    /// Zoom/pan feature state — 1 = fit (no zoom); presentation-only, same
    /// reasoning as `compareMode` above: `EditState`/`EditPipeline` are
    /// untouched, this only controls the on-screen render via
    /// `MetalImageView`'s `zoomScale`/`panOffset`/`onScrollZoom`.
    /// Available in the normal Adjust/Looks view AND Compare (both modes); NOT
    /// available in Crop/WB-picking/red-eye-placement — see `canZoom` and
    /// the `.onChange`/arm-action resets below, mirroring `compareMode`'s
    /// own established mutual-exclusion pattern.
    @State private var zoomScale: CGFloat = 1
    /// Device pixels per point of the window the Editor is in (1:1 is measured in device pixels).
    @Environment(\.displayScale) private var displayScale
    /// Fit-rect-normalized, SwiftUI y-DOWN — see `ImageRenderer.
    /// fitted(_:into:zoomScale:panOffsetNorm:)`'s own doc comment for
    /// where this gets converted to the renderer's y-UP space.
    @State private var panOffset: CGSize = .zero
    /// Space is held while the Remove tool is active: the drag-to-pan layer is mounted for as long as it is (`RetouchZoomRules`). Reset
    /// whenever the tool ends or the image pane loses keyboard focus, so a lost key-up cannot leave it on.
    @State private var isSpaceHeld = false
    /// The zoom the Crop tab's Z key returns to (set when Z zooms back out to fit). UI-only.
    @State private var cropRememberedZoom: CGFloat?

    /// The Adjust panel's own presentation-only state (section expansion,
    /// histogram mode, selected Selective Color band). Owned HERE rather than
    /// inside `AdjustTabView` because `editControls` swaps tab bodies with a
    /// `switch`, which would destroy child-owned `@State` on every switch to
    /// Crop and back — see `AdjustPanelState`'s own doc comment.
    @State private var adjustPanel = AdjustPanelState(
        editSections: AdjustSectionExpansion(stored: AppPreferences.shared.editPanelOpenSections))
    /// Per-tab sidebar scroll offsets and the retouch-spot / Point Color selections remembered across tab switches (`TabMemory`).
    @State private var tabMemory = TabMemory()
    /// The tab the user was on when they entered Crop, so Crop's Done returns there (`EditorTab.cropDoneDestination`). Cleared on any exit.
    @State private var cropReturnTab: EditorTab?
    /// The Looks tab's thumbnail previews. Owned here, not by `LooksTabView`, which is torn down on every tab switch.
    @StateObject private var lookPreviews = LookPreviewModel()

    /// The on-screen rect the image currently occupies, fit against the
    /// ACTUAL displayed extent (post-straighten/perspective, crop-zeroed) —
    /// see the historical note on this distinction in the crop-overlay
    /// block below. `nil` until an image is loaded and the pane has been
    /// laid out at least once.
    private var currentFitRect: CGRect? {
        guard let image = document.currentImage, containerSize.width > 0, containerSize.height > 0 else {
            return nil
        }
        return AspectFit.rect(
            fitting: EditPipeline.apply(displayEditState, to: image).extent.size,
            in: containerSize
        )
    }

    /// Side by Side's left/right fit rects, in the SAME `containerSize`
    /// (points) space `currentFitRect` uses — reused by both the scroll
    /// handler (to decide which half the cursor is zooming) and the
    /// `PanOverlay`s rendered in `editorContent`'s `ZStack`. `nil` until
    /// laid out, matching `currentFitRect`'s own contract.
    private var sideBySideFitRects: (left: CGRect, right: CGRect)? {
        guard let image = document.currentImage, containerSize.width > 0, containerSize.height > 0 else {
            return nil
        }
        let edited = EditPipeline.apply(displayEditState, to: image)
        return CompareLayout.sideBySideFitRects(imageSize: edited.extent.size, drawableSize: containerSize)
    }

    /// Turns a raw scroll-wheel event (from `MetalImageView.onScrollZoom`,
    /// reported as a y-DOWN fraction of the WHOLE image pane) into a new
    /// zoom level + cursor-centered pan. Re-expresses the pane-relative
    /// cursor fraction against whichever fit rect is actually being
    /// zoomed (the single `currentFitRect`, or — in Side by Side — the
    /// specific half the cursor is over) before handing off to
    /// `ZoomPanGeometry`, which only ever reasons in fit-rect-normalized
    /// terms.
    private func handleScrollZoom(paneFraction: CGPoint, delta: CGFloat) {
        let cap = max(ZoomPanGeometry.maxZoom(oneToOne: oneToOneZoom), zoomScale) // never below the current zoom: a window or crop change must not turn a zoom-in into a zoom-out
        applyZoom(paneFraction: paneFraction) { ZoomPanGeometry.steppedZoom(current: $0, scrollDelta: delta, maxZoom: cap) }
    }

    /// A trackpad pinch: same gating (`canZoom`), state and pan maths as scroll-zoom, only the zoom-factor mapping differs.
    private func handleMagnifyZoom(paneFraction: CGPoint, magnification: CGFloat) {
        let cap = max(ZoomPanGeometry.maxZoom(oneToOne: oneToOneZoom), zoomScale)
        applyZoom(paneFraction: paneFraction) { ZoomPanGeometry.magnifiedZoom(current: $0, magnification: magnification, maxZoom: cap) }
    }

    /// The zoom at which one image pixel covers one device pixel for the picture (or, in Side by Side, the left picture) as it is shown
    /// now; nil until laid out. Cheap: building the pipeline graph for its `.extent` renders nothing (the same read `currentFitRect` does).
    private var oneToOneZoom: CGFloat? {
        guard let image = document.currentImage, let fitRect = compareMode == .sideBySide ? sideBySideFitRects?.left : currentFitRect else { return nil }
        return ZoomPanGeometry.oneToOneZoom(
            extent: EditPipeline.apply(displayEditState, to: image).extent.size, fitRect: fitRect, backingScale: displayScale)
    }

    /// Z / View > Actual Pixels: 1:1 about the picture's centre (not the pane's: in Side by Side the pane centre is the seam), or back to fit
    /// when already there. A picture that is shown at 1:1 or MORE at fit
    /// (a small image in a big pane, `oneToOne <= 1`, within the snap tolerance) cannot go further in, so the command just returns to fit.
    private func toggleActualPixels() {
        guard let oneToOne = oneToOneZoom, oneToOne > 1 + ZoomPanGeometry.snapTolerance, !ZoomPanGeometry.isActualPixels(zoom: zoomScale, oneToOne: oneToOne) else {
            zoomScale = ZoomPanGeometry.minZoom
            panOffset = .zero
            return
        }
        let target = ZoomPanGeometry.centredZoom(from: zoomScale, pan: panOffset, to: oneToOne)
        zoomScale = target.zoom
        panOffset = target.pan
    }

    private func applyZoom(paneFraction: CGPoint, newZoomFor: (CGFloat) -> CGFloat) {
        guard canZoom else { return }
        let cursorPoint = CGPoint(x: paneFraction.x * containerSize.width, y: paneFraction.y * containerSize.height)
        let targetFitRect: CGRect
        if compareMode == .sideBySide, let (leftRect, rightRect) = sideBySideFitRects {
            targetFitRect = cursorPoint.x < containerSize.width / 2 ? leftRect : rightRect
        } else if let fitRect = currentFitRect {
            targetFitRect = fitRect
        } else {
            return
        }
        let cursorFraction = ZoomPanGeometry.cursorFractionInFitRect(cursor: cursorPoint, fitRect: targetFitRect)
        let newZoom = newZoomFor(zoomScale)
        let newPan = ZoomPanGeometry.panForZoomAboutCursor(
            oldZoom: zoomScale, newZoom: newZoom, cursorFraction: cursorFraction, oldPan: panOffset
        )
        zoomScale = newZoom
        panOffset = ZoomPanGeometry.clampedPan(newPan, zoom: newZoom)
    }

    // MARK: - View commands and bare app keys (A3 / B4)

    /// The state `ViewCommandRules` reads, built fresh when a command runs.
    private func viewCommandContext() -> ViewCommandContext {
        var c = ViewCommandContext()
        c.mode = cull.isActive ? .cull : (showLibrary ? .library : .editor)
        c.hasOpenImage = document.currentImage != nil
        c.loadInFlight = document.isLoadInFlight
        c.renameWorking = renameModel.isWorking
        c.modalUp = NSApp.keyWindow?.attachedSheet != nil || anySheetPresented || otherSheetIsPresented
        c.editorPopoverOpen = catalog.editorPopoverOpen || isHistoryPresented
        c.canExport = showLibrary && !exportDisabled
        c.canZoom = canZoom
        c.canCompare = EditorRailActionRules.canCompare(hasImage: c.hasOpenImage, isCropping: isCroppingActive, armed: armedModes)
        c.canRevert = EditorRailActionRules.canRevert(
            hasImage: c.hasOpenImage, isEffectivelyIdentity: document.editState.isEffectivelyIdentity, loadInFlight: c.loadInFlight,
            isSwitchingToOriginal: document.isSwitchingToOriginal)
        c.compareMode = compareMode
        c.selectedTab = selectedTab
        c.filmstripVisible = isFilmstripVisible
        c.infoPanelVisible = isInfoPanelVisible
        return c
    }

    /// The coarse state the View menu reads, published by `EditorViewBridgeModifier` (no zoom, pan or slider state: the scene re-runs
    /// its body whenever this changes). Export is only evaluated in the Library: `photosToExport` filters the whole library.
    private var editorViewStatus: EditorViewStatus {
        let hasImage = document.currentImage != nil
        return EditorViewStatus(
            compareMode: compareMode, selectedTab: selectedTab, filmstripVisible: isFilmstripVisible, infoPanelVisible: isInfoPanelVisible,
            canCompare: EditorRailActionRules.canCompare(hasImage: hasImage, isCropping: isCroppingActive, armed: armedModes),
            canRevert: EditorRailActionRules.canRevert(
                hasImage: hasImage, isEffectivelyIdentity: document.editState.isEffectivelyIdentity, loadInFlight: document.isLoadInFlight,
                isSwitchingToOriginal: document.isSwitchingToOriginal),
            canExport: showLibrary && !exportDisabled, canZoom: canZoom, hasOpenImage: hasImage,
            blocked: anySheetPresented || otherSheetIsPresented || isHistoryPresented)
    }

    /// The toolbar Export button's own disabled expression, shared with the View menu's status.
    private var exportDisabled: Bool { photosToExport.isEmpty || exportModel.isExporting || renameModel.isWorking }

    /// Runs a view command (from the View menu or a bare key). Re-checks the rule at run time, so a stale request cannot bypass it.
    private func performViewCommand(_ command: ViewCommand) {
        guard ViewCommandRules.isEnabled(command, context: viewCommandContext()) else { return }
        switch command {
        case .showLibrary:
            showLibrary = true
        case .toggleBefore, .toggleSideBySide, .setCompare:
            if let next = ViewCommandRules.compareMode(after: command, from: compareMode) { compareMode = next }
        case .selectTab(let tab):
            selectedTab = tab
        case .showEditor:
            // Switches only, like the toolbar toggle: it does not open the focused photo.
            showLibrary = false
        case .toggleCropZoom:
            let next = CropZoomRules.toggledZoom(current: zoomScale, remembered: cropRememberedZoom)
            zoomScale = next.zoom
            panOffset = .zero
            cropRememberedZoom = next.remembered
        case .toggleActualPixels:
            toggleActualPixels()
        case .zoomToFit:
            zoomScale = ZoomPanGeometry.minZoom
            panOffset = .zero
        case .toggleFilmstrip:
            isFilmstripVisible.toggle()
        case .toggleInfoPanel:
            isInfoPanelVisible.toggle()
            AppPreferences.shared.libraryInfoPanelVisible = isInfoPanelVisible
        case .revertToOriginal:
            document.revertToOriginal()
        case .closePhoto:
            if let reason = closeEditorPhotoNow() { catalog.post(.error("Couldn't close the photo", reason)) }
        case .export:
            exportModel.beginExport()
        }
    }

    /// A bare-letter app key typed in the Library (E) or the Editor. Ignored while a text field has focus (the search field, a slider type-in, a sheet or
    /// popover field: all have an `NSTextView` first responder), while any sheet or popover is up, and with Command / Control.
    /// A held key is swallowed (handled, nothing done) so it neither flickers nor beeps.
    private func handleAppKey(_ keyPress: KeyPress) -> KeyPress.Result {
        guard !cull.isActive, let character = keyPress.characters.first else { return .ignored }
        let modifiers = keyPress.modifiers
        let modalUp = NSApp.keyWindow?.attachedSheet != nil || anySheetPresented || otherSheetIsPresented
            || catalog.editorPopoverOpen || isHistoryPresented
        guard let command = AppKeyGate.resolve(
            character: character, mode: showLibrary ? .library : .editor,
            command: modifiers.contains(.command), control: modifiers.contains(.control),
            option: modifiers.contains(.option), shift: modifiers.contains(.shift),
            textFieldFocused: NSApp.keyWindow?.firstResponder is NSTextView, modalUp: modalUp, isRepeat: false),
            case let resolved = ViewCommandRules.resolvingZoomKey(command, selectedTab: selectedTab),
            ViewCommandRules.isEnabled(resolved, context: viewCommandContext()) else { return .ignored }
        if keyPress.phase != .repeat { performViewCommand(resolved) }
        return .handled
    }

    // MARK: - D8 (IMPROVEMENTS.md): keyboard paths for the point-placement/pan overlays

    /// One dispatch point for every key the image pane handles while it
    /// holds keyboard focus (`isImagePaneFocused`). Bails immediately
    /// unless `keyPress.modifiers.isDisjoint(with: [.command, .option,
    /// .control])` — the D4-final form (see that feature's own
    /// `PROGRESS.md` write-up): subtracting an "allowed" set like
    /// `.shift` instead would reject every arrow press outright, since
    /// macOS tags arrow-key events with `.numericPad`/`.function`
    /// regardless of any real modifier.
    private func handleImagePaneKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        // The bare app keys (`\` Y G E L Q M R) come FIRST: the modifier guard below rejects Option, which `\` needs on German and
        // French layouts, and the point-placement branch returns early. None of them is Escape, Return, an arrow or Delete
        // (`ViewCommandsTests.testAppKeysNeverShadowControlKeys`), so nothing below is shadowed.
        if handleAppKey(keyPress) == .handled { return .handled }
        let semanticModifiers: EventModifiers = [.command, .option, .control]
        guard keyPress.modifiers.isDisjoint(with: semanticModifiers) else { return .ignored }

        // Reviewer-caught: the render branches in `pointAndZoomOverlays`
        // all defensively re-check `!isCroppingActive` on top of
        // `isPickingWhiteBalance`/`isPlacingRedEyeCorrections` (trusting
        // `.onChange(of: selectedTab)` to have disarmed both isn't enough
        // for THEM), so the key path matches that same discipline rather
        // than trusting the invariant silently — if it ever breaks, this
        // fails closed (falls through to the pan branch, or `.ignored`)
        // instead of committing a point against a crop-mode `fitRect`
        // with no crosshair even drawn.
        // Targeted adjustment: Escape COMMITS a drag in progress as its one history step (same as every other way a drag ends) and
        // disarms, in this one handler; other keys fall through.
        if !isCroppingActive, isTargetedArmed, keyPress.key == .escape {
            document.endTargetedDrag()
            interactionMode = .none
            return .handled
        }
        if !isCroppingActive,
           isPickingWhiteBalance || isPlacingRedEyeCorrections || isPickingPointColor || isPickingColorRange
            || isPickingSubject {
            return handlePointPlacementKeyPress(keyPress)
        }
        // Phase 7 slice 2: same defensive re-check discipline as the
        // branch above — `!isCroppingActive` on top of `isEditingMask`,
        // not trusting `.onChange(of: selectedTab)` alone.
        //
        // Only intercept when `handleMaskKeyPress` actually handles the
        // key (Escape); any other key falls through to the pan branch
        // below. A selected mask (either kind) currently forces `canZoom
        // == false` again (see that property's own doc comment), so pan
        // can't fire regardless — but Session A briefly had a window
        // where a selected `.linear` mask left `canZoom` true while this
        // routing still unconditionally swallowed every key, silently
        // breaking arrow-key panning. Keeping this narrower
        // only-intercept-on-`.handled` form is defensive practice against
        // that same class of regression recurring, independent of
        // whichever kind currently does or doesn't block zoom.
        // Spot removal: Delete removes the selected spot, Escape deselects then stops the tool (`RetouchKeyAction`). Same
        // only-intercept-on-`.handled` form as the branches below, so any other key still reaches pan handling.
        if !isCroppingActive, selectedTab == .retouch, isPlacingRetouchSpot || isEditingRetouchSpot {
            if handleRetouchKeyPress(keyPress) == .handled { return .handled }
        }
        if !isCroppingActive, isEditingMask {
            let maskResult = handleMaskKeyPress(keyPress)
            if maskResult == .handled { return maskResult }
        }
        // Point Color Slice B: same only-intercept-on-`.handled` discipline
        // as the mask branch above, for the SAME reason. Reviewer-caught
        // gap: without this, a merely-SELECTED (not currently picking)
        // Point Color instance had no keyboard way to deselect at all —
        // the branch above only covers the picking-mode Escape stage
        // (`handlePointPlacementKeyPress`, reached while `isPickingPointColor`
        // is still true); once the eyedropper disarms, `isPickingPointColor`
        // goes false and nothing else routed Escape to the selection itself.
        if !isCroppingActive, isPointColorSelected {
            let pointColorResult = handlePointColorKeyPress(keyPress)
            if pointColorResult == .handled { return pointColorResult }
        }
        // Rating / flag / label keys (1-5, P/X/U/F/., 6-9 — `0` stays "reset zoom"): the same table as the Library grid. Only when
        // the open photo has a catalog row (`editorMeta.apply` is false otherwise, so any other key still reaches pan handling).
        if !isCroppingActive, let character = keyPress.characters.first,
           let command = PhotoKeyCommand.command(for: character, allowsZero: false) {
            // A held photo key repeats: swallow it (handled) without acting, but only when a catalog row exists, so with none the
            // key still falls through to pan handling exactly as a fresh press does.
            if !PhotoKeyCommand.acts(onRepeat: keyPress.phase == .repeat) {
                if editorMeta.photo != nil { return .handled }
            } else if editorMeta.apply(command) {
                return .handled
            }
        }
        if canZoom, zoomScale > 1, compareMode != .split {
            return handlePanKeyPress(keyPress)
        }
        return .ignored
    }

    /// The rating / flag / label / Info / Copy Settings bar under the photo (outside the image `GeometryReader`, so the fit rect simply
    /// shrinks). Extracted from `editorSplitView` — this file's type-checker ceiling.
    private var editorRatingBar: some View {
        EditorRatingBarHost(document: document, meta: editorMeta, canCopy: document.currentImage != nil, onCopy: {
            pasteModel.copy(document.editState, fileName: document.currentFileName ?? "photo")
        }, info: editorInfo, onInfo: toggleEditorInfo,
           keywords: editorKeywords, onKeywords: toggleEditorKeywords, allKeywords: catalog.keywords)
    }

    /// The Info button / ⌘I: closes the popover (saving) or opens it on the open photo's catalog row.
    private func toggleEditorInfo() {
        guard !showLibrary, !editorKeywords.isOpen else { return } // never two popovers at once
        editorInfo.toggle(photo: editorMeta.photo, currentInfo: { catalog.info(for: $0) })
    }

    /// The Keywords button / ⌘K: closes the popover (saving) or opens it on the open photo's own catalog row (a virtual copy has its own keywords).
    private func toggleEditorKeywords() {
        guard !showLibrary, !editorInfo.isOpen else { return } // never two popovers at once
        editorKeywords.toggle(photo: editorMeta.photo, current: { catalog.keywords(for: $0) }, known: catalog.keywords)
    }

    /// The grid's own row for the open photo. The path is read ONCE (not per element: `URL.path` in the closure measured ~70x
    /// slower), and nothing is scanned with no photo open — this runs on every body evaluation, including each slider tick.
    private var openPhotoGridRow: Photo? {
        guard let openKey = document.currentEditKey else { return nil }
        return catalog.photos.first(where: { $0.editKey == openKey })
    }

    /// Points the culling pass at the catalog: photos in the Library's order, live rows, the same rating / flag / label setters the grid
    /// and the Editor bar use, and the grid thumbnail as an instant placeholder.
    private func configureCull() {
        cull.configure(CullEnvironment(
            photos: { catalog.displayedPhotos },
            rows: { Dictionary(catalog.photos.compactMap { row in row.id.map { ($0, row) } }, uniquingKeysWith: { first, _ in first }) },
            setRating: { catalog.setRating($0, for: $1) },
            setFlag: { catalog.setFlagStatus($0, for: $1) },
            setLabel: { catalog.setColorLabel($0, for: $1) },
            thumbnail: { await catalog.thumbnail(for: $0) },
            quickPreview: { photo, size in
                guard catalog.preferences.quickRawPreviews else { return nil }
                return await CullPreviewCache.quickPreview(for: photo, pixelSize: size)
            },
            stacks: { catalog.stacks },
            expandedStackIDs: { catalog.expandedStackIDs }))
    }

    /// Leaves culling for where it started (the Library, or the Editor when it began there), the grid focused on the photo the pass ended on.
    private func exitCulling() {
        let destination = CullExitRules.destination(returnsToEditor: cull.returnsToEditor, openEditKey: document.currentEditKey)
        if let last = cull.end() { catalog.focusedPhotoPath = last.editKey }
        catalog.normalizeFocus() // the pass may have expanded a stack the grid shows collapsed, so the last culled photo can be hidden in it
        showLibrary = destination == .library
    }

    /// Leaves culling and opens the current photo in the Editor (the same path as a grid double-click).
    private func openFromCulling(_ photo: Photo) {
        guard !renameModel.isWorking else { return }
        _ = cull.end()
        showLibrary = false
        Task {
            await catalog.ensureAccessActive(forPhotoAt: photo.path)
            await document.load(photo: photo)
        }
    }

    /// Points `editorMeta` at the catalog (resolver reads the grid's already-updated rows first, then the database) and looks the
    /// open photo up again.
    private func syncEditorMeta() {
        editorMeta.configure(
            resolve: { key in
                if let row = catalog.photos.first(where: { $0.editKey == key }) { return row }
                // A master's edit key is its path; a copy's is path + version key (a copy outside the current collection is not in `photos`).
                return try await catalog.catalogedPhoto(editKey: key)
            },
            setRating: { catalog.setRating($0, for: $1) },
            setFlagStatus: { catalog.setFlagStatus($0, for: $1) },
            setColorLabel: { catalog.setColorLabel($0, for: $1) })
        editorInfo.configure { info, fields, photos in catalog.setInfo(info, fields: fields, forPhotos: photos) }
        editorKeywords.configure { adding, removing, photo in catalog.applyKeywordEdits(adding: adding, removing: removing, for: photo) }
        editorMeta.sync(path: document.currentEditKey, isLoading: document.isLoadInFlight)
    }

    /// Pans an off-screen spot to the centre when it is selected while zoomed in (selecting from the sidebar no longer resets zoom, so the
    /// spot could otherwise be out of view — and Delete would remove something the user cannot see). A spot already comfortably in
    /// view, or any selection at fit size, changes nothing.
    private func revealRetouchSpot(_ id: UUID?) {
        guard let id, zoomScale > 1, let fitRect = currentFitRect,
              let spot = document.editState.retouchSpots.first(where: { $0.id == id }), spot.isFinite else { return }
        let displayed = ZoomPanGeometry.displayedRect(fitRect: fitRect, zoom: zoomScale, pan: panOffset)
        guard !RetouchOverlayGeometry.isCentreVisible(of: spot, pictureRect: displayed, paneSize: containerSize) else { return }
        panOffset = ZoomPanGeometry.panToCenter(spotX: spot.x, spotYUp: spot.y, zoom: zoomScale)
    }

    /// Selects spot `id` from a click on the photo (the Place Spots tool stays armed; the other overlay-owning selections clear so two
    /// sets of drag handles are never live at once).
    private func selectRetouchSpotOnImage(_ id: UUID) {
        adjustPanel.selectedMaskID = nil
        adjustPanel.selectedPointColorID = nil
        adjustPanel.selectedRetouchSpotID = id
    }

    /// A spot placed with the tool at a normalized `position`: one undo step (`ImageDocumentModel.addRetouchSpot`), then it becomes
    /// the selection; a spot the user SIZED by dragging also sets the radius the next plain click uses.
    private func placeRetouchSpot(at position: (x: Double, y: Double), radius: Double, sized: Bool) {
        guard let id = document.addRetouchSpot(atNormalized: position, radius: radius) else { return }
        selectRetouchSpotOnImage(id)
        if sized { adjustPanel.retouchNewSpotRadius = radius }
    }

    private func handleRetouchKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        let isDelete = keyPress.key == .delete || keyPress.key == .deleteForward
        let selected = isEditingRetouchSpot ? adjustPanel.selectedRetouchSpotID : nil
        switch RetouchKeyAction.action(isEscape: keyPress.key == .escape, isDelete: isDelete,
                                       hasSelection: selected != nil, isArmed: isPlacingRetouchSpot) {
        case .deleteSelected:
            if let id = selected { document.deleteRetouchSpot(id: id) }
            adjustPanel.selectedRetouchSpotID = nil
            return .handled
        case .deselect:
            adjustPanel.selectedRetouchSpotID = nil
            return .handled
        case .disarm:
            interactionMode.disarm(.placingRetouchSpot)
            return .handled
        case .ignore:
            return .ignored
        }
    }

    /// Escape deselects the currently-selected Point Color instance — the
    /// `isEditingMask`/`handleMaskKeyPress` analogue for this kind. No
    /// intermediate "picking-only" stage needed here the way brush masks
    /// have: that stage already exists one level up, inside
    /// `handlePointPlacementKeyPress` (Point Color's eyedropper IS routed
    /// through the shared point-placement dispatch — D14, IMPROVEMENTS.md,
    /// Color Range's own eyedropper now routes through the exact same
    /// dispatch too) — by the time control reaches here,
    /// `pointColorPickingID` is already `nil` and only the SELECTION
    /// remains to clear.
    private func handlePointColorKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        guard keyPress.key == .escape else { return .ignored }
        adjustPanel.selectedPointColorID = nil
        return .handled
    }

    /// Escape deselects the currently-edited mask — matches every other
    /// Editor mode's own Escape behavior (`handlePointPlacementKeyPress`
    /// below), and without it there would be no keyboard way to leave
    /// mask-editing (which, given `canZoom`'s own mask gate, means no
    /// keyboard way to re-enable zoom either). Arrow-key nudge/resize of
    /// either overlay itself is deliberately deferred — `MaskDetailView`'s
    /// slider rows (14 for `.radial`, 12 for `.linear`) are this slice's
    /// accessibility answer, matching how `CropOverlayView` covers the
    /// same bar via `CropTabView`'s sliders. `.brush` (Phase 7 slice 4) is
    /// the one kind this reasoning does NOT extend to — a stroke's own
    /// shape has no slider equivalent; see `IMPROVEMENTS.md`'s D11 for
    /// that gap. NOT `phase == .down`-gated: a
    /// repeated deselect is idempotent, the same reasoning
    /// `handlePointPlacementKeyPress`'s own Escape case uses. The caller
    /// only short-circuits on `.handled` (Escape) — any other key falls
    /// through to pan handling, see that call site's own comment for why.
    private func handleMaskKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        guard keyPress.key == .escape else { return .ignored }
        // Phase 7 slice 4: two-stage, mirroring `handlePointPlacementKeyPress`'s
        // own Escape-disarms-without-committing shape. While actively
        // painting, Escape disarms paint mode ONLY (whatever's already
        // painted survives, or the never-painted mask is discarded by
        // `discardUnpaintedBrushMask` via the falling-edge `.onChange`
        // below) — the mask stays selected, so a SECOND Escape is still
        // needed to deselect, matching every other mode's "one Escape per
        // stage" shape.
        if isPaintingBrush {
            // Guarded by `isPaintingBrush`, so `interactionMode` is exactly
            // `.paintingBrush` here — a blanket `.none` is safe (nothing
            // else could be armed under the one-at-a-time invariant).
            interactionMode = .none
            return .handled
        }
        // D14 (IMPROVEMENTS.md): Color Range's own eyedropper-Escape stage
        // USED to live here (a bespoke branch mirroring `.brush`'s own
        // two-stage shape above), back when it was mouse-only and never
        // reached `handleImagePaneKeyPress`'s point-placement dispatch at
        // all. Now that `isPickingColorRange` is included in THAT dispatch's
        // own arm-check, Escape while picking is caught by
        // `handlePointPlacementKeyPress`'s `.escape` case before control
        // ever reaches this function — this function only ever sees Escape
        // for the SECOND stage (deselecting an already-disarmed mask,
        // the `adjustPanel.selectedMaskID = nil` line below), matching how
        // Point Color's own two stages are already split across
        // `handlePointPlacementKeyPress` (picking) and
        // `handlePointColorKeyPress` (selection) rather than living
        // together in one function.
        adjustPanel.selectedMaskID = nil
        return .handled
    }

    /// F5: deletes `id` iff it's a `.brush` mask that was armed for
    /// painting and NEVER PAINTED (no points, geometry-only/identity
    /// adjustments) — i.e. exactly the "Add Brush, then Escape/switch away
    /// without drawing" case. Wired to `brushPaintingMaskID`'s change (see
    /// the `.onChange` below), which covers every disarm route EXCEPT
    /// PHOTO SWITCH (Escape, natural stroke end via `onStrokeEnded`, tab
    /// switch, Compare, WB, Red-Eye, selecting another mask, collapsing
    /// the Masks tab ARE all covered — confirmed, not just claimed,
    /// via a reviewer trace) in ONE place, rather than needing each disarm
    /// site to separately remember this cleanup. Never fires for "Redraw
    /// Stroke" on an already-painted mask: that mask has real points (F5
    /// also mandates `BrushMaskOverlayView`'s `onChanged` never clears
    /// `brushPoints` before the new gesture's first point), so
    /// `brushPoints.isEmpty` is false the whole time.
    ///
    /// Reviewer-caught (real, not fixed this slice — see IMPROVEMENTS.md's
    /// D13, FIXED 2026-10-14 by `ImageDocumentModel.willSwitchPhoto` ->
    /// `discardUnfinishedPlaceholders`): switching PHOTOS while an unpainted brush mask is armed WAS
    /// not covered, despite this doc comment previously claiming otherwise (the history of that gap follows). `ImageDocumentModel.load(from:)` sets `currentURL` and
    /// `editState` to the INCOMING photo synchronously, in the same block
    /// — by the time `.onChange(of: document.currentURL)` below fires and
    /// clears `brushPaintingMaskID`, `document.editState.masks` is
    /// already the new photo's array, so `discardUnpaintedBrushMask`
    /// looks the old id up in the WRONG photo and silently no-ops, while
    /// the outgoing photo's phantom empty mask has already been flushed
    /// to its own sidecar. Fixing this properly needs the cleanup to run
    /// BEFORE `load(from:)` swaps state, at every photo-switch call site
    /// (filmstrip, Library grid, ⌘←/⌘→) or via a hook inside
    /// `ImageDocumentModel` itself — out of scope for this slice's own
    /// `ContentView`-only disarm mechanism.
    /// D41: Rename / Undo Rename are Library actions, but the Editor still holds the last-opened photo (nothing ever closes it), and the
    /// rename rules refuse a batch that contains the photo the Editor holds. So, ONLY while the Library is showing and ONLY when that
    /// photo is part of the batch, close it first: `closePhoto()` flushes its edits (and history) and refuses, leaving the photo open and
    /// the batch blocked as before, when they cannot be saved. Every rename rule still runs afterwards (the open-photo and busy gates are untouched).
    /// Returns false when the close was REFUSED: the caller must then NOT start the rename (one message only, never an alert plus a sheet).
    /// `canStart` uses the same stale-sheet rule `RenameModel.begin` uses (a sheet flagged up but never visible does not block).
    private func closeEditorPhotoIfInBatch(paths: [String], canStart: Bool) -> Bool {
        guard EditorCloseForRename.shouldClose(
            showLibrary: showLibrary, cullActive: cull.isActive, openPath: document.currentURL?.path, batchPaths: paths,
            canStart: canStart && !renameModel.isWorking && renameProviders.busyReason() == nil) else { return true }
        if let reason = closeEditorPhotoNow() {
            catalog.post(.error("Couldn't rename yet", reason))
            return false
        }
        return true
    }

    /// THE one place the Editor's photo is closed (rename, Move to Trash, Relocate Folder and Photo > Close Photo all come here). Returns the
    /// refusal text, or nil when the photo was closed or none was open.
    private func closeEditorPhotoNow() -> String? {
        if case .refused(let reason) = document.closePhoto() { return reason }
        return nil
    }

    /// The hook `TrashModel` / `RelocateFolderModel` call AFTER their own checks passed: closes the open photo when it is in `scope`, in the
    /// Library only. Returns the refusal text (the model then reports it and does NOT run), or nil to go on.
    private func closeEditorPhotoForAction(_ scope: EditorCloseForAction.Scope) -> String? {
        guard EditorCloseForAction.shouldClose(
            showLibrary: showLibrary, cullActive: cull.isActive, openPath: document.currentURL?.path, scope: scope) else { return nil }
        return closeEditorPhotoNow()
    }

    /// Photo-switch cleanup (D13): the same three discards the disarm `.onChange`s run, but for whatever is armed RIGHT NOW and while the
    /// document still holds the photo being left — `ImageDocumentModel.willSwitchPhoto` calls this before `load(from:)` flushes the sidecar.
    private func discardUnfinishedPlaceholders() {
        discardUnpaintedBrushMask(brushPaintingMaskID)
        discardUnpickedColorRangeMask(colorPickingMaskID)
        discardUnpickedPointColor(pointColorPickingID)
    }

    private func discardUnpaintedBrushMask(_ id: UUID?) {
        guard let id, let mask = document.editState.masks.first(where: { $0.id == id }) else { return }
        guard mask.kind == .brush, mask.brushPoints.isEmpty, mask.isIdentity else { return }
        document.editState.masks.removeAll { $0.id == id }
        if adjustPanel.selectedMaskID == id {
            adjustPanel.selectedMaskID = nil
        }
    }

    /// Phase 7 slice 5 (second half): the `.colorRange` analogue of
    /// `discardUnpaintedBrushMask` — deletes `id` iff it's a `.colorRange`
    /// mask that was armed for the eyedropper and NEVER PICKED (no
    /// `colorRangeHasTarget`, geometry-only/identity adjustments), i.e.
    /// exactly the "Add Color, then Escape/switch away without tapping"
    /// case. Wired to `colorPickingMaskID`'s change the same way, and
    /// inherits that mechanism's own documented photo-switch gap (see
    /// `discardUnpaintedBrushMask`'s own doc comment and IMPROVEMENTS.md's
    /// D13 — not re-litigated here, same root cause, same accepted scope).
    private func discardUnpickedColorRangeMask(_ id: UUID?) {
        guard let id, let mask = document.editState.masks.first(where: { $0.id == id }) else { return }
        guard mask.kind == .colorRange, !mask.colorRangeHasTarget, mask.isIdentity else { return }
        document.editState.masks.removeAll { $0.id == id }
        if adjustPanel.selectedMaskID == id {
            adjustPanel.selectedMaskID = nil
        }
    }

    /// Point Color Slice B: the Point Color analogue of
    /// `discardUnpickedColorRangeMask` — deletes `id` iff it's an instance
    /// that was armed for the eyedropper and NEVER PICKED (no `hasTarget`,
    /// identity adjustments — `PointColor.isIdentity` is exactly this,
    /// adjustment fields only, matching `Mask.isIdentity`), i.e. exactly
    /// the "Add Point Color, then Escape/switch away without tapping"
    /// case. Wired to `pointColorPickingID`'s change the same way, and
    /// inherits that mechanism's own documented photo-switch gap (see
    /// `discardUnpaintedBrushMask`'s own doc comment and IMPROVEMENTS.md's
    /// D13 — not re-litigated here, same root cause, same accepted scope).
    private func discardUnpickedPointColor(_ id: UUID?) {
        guard let id, let pointColor = document.editState.pointColors.first(where: { $0.id == id }) else { return }
        guard !pointColor.hasTarget, pointColor.isIdentity else { return }
        document.editState.pointColors.removeAll { $0.id == id }
        if adjustPanel.selectedPointColorID == id {
            adjustPanel.selectedPointColorID = nil
        }
    }

    /// Arrow keys move `crosshairPosition`; Return commits (samples WB,
    /// toggles a Red-Eye point, or picks a Point Color/Color Range target
    /// at the crosshair — see `commitPointPlacement`); Escape disarms
    /// without committing — a
    /// genuinely NEW capability, since today there's no way to leave
    /// point-placement mode without a mouse click on the toolbar button
    /// or switching tabs.
    private func handlePointPlacementKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        switch keyPress.key {
        case .leftArrow:
            crosshairPosition = CrosshairGeometry.moved(crosshairPosition, dx: -CrosshairGeometry.step, dy: 0)
        case .rightArrow:
            crosshairPosition = CrosshairGeometry.moved(crosshairPosition, dx: CrosshairGeometry.step, dy: 0)
        case .upArrow:
            crosshairPosition = CrosshairGeometry.moved(crosshairPosition, dx: 0, dy: -CrosshairGeometry.step)
        case .downArrow:
            crosshairPosition = CrosshairGeometry.moved(crosshairPosition, dx: 0, dy: CrosshairGeometry.step)
        case .return:
            // Reviewer-caught: `.onKeyPress` defaults to `[.down, .repeat]`
            // phases, and committing is NOT idempotent for Red-Eye
            // (add-or-remove) — holding Return past the key-repeat delay
            // would toggle the same point on/off at repeat rate, a real
            // parity coin-flip plus a burst of spurious `editState`
            // mutations (undo history + sidecar debounce). Only the
            // initial press commits; repeats are swallowed (still
            // `.handled`, not `.ignored`, so a held Return doesn't leak
            // through to whatever's behind this pane).
            guard keyPress.phase == .down else { return .handled }
            commitPointPlacement()
        case .escape:
            // This function is only ever reached while one of WB/Red-Eye/
            // Point-Color/Color-Range is armed (the dispatch guard in
            // `handleImagePaneKeyPress` below) — brush painting is never
            // among them, so a blanket `.none` can't disarm it by mistake.
            interactionMode = .none
        default:
            return .ignored
        }
        return .handled
    }

    /// Commits the keyboard crosshair's current position. For WB, the
    /// EXACT same call the mouse tap handler makes (see
    /// `pointAndZoomOverlays`), then disarms — matching that handler's
    /// own one-shot behavior. For Red-Eye, reuses `RedEyeHitTest.
    /// toggling` — the SAME pure add-or-remove decision `RedEyeOverlayView.
    /// toggle(at:)` itself calls, extracted during D8 specifically so this
    /// and that mouse path can't silently drift apart (reviewer-caught: an
    /// earlier version reimplemented the sequence here by hand, sharing
    /// only the threshold constant, not the actual logic).
    private func commitPointPlacement() {
        guard let fitRect = currentFitRect else { return }
        if isPickingWhiteBalance {
            document.pickWhiteBalance(normalizedX: crosshairPosition.x, normalizedY: crosshairPosition.y)
            interactionMode.disarm(.pickingWhiteBalance)
        } else if isPlacingRedEyeCorrections {
            document.editState.redEyePoints = RedEyeHitTest.toggling(
                crosshairPosition, in: document.editState.redEyePoints, fitRect: fitRect,
                threshold: RedEyeOverlayView.hitTestThreshold
            )
        } else if let id = pointColorPickingID {
            // One-shot, matching WB's own shape above (not Red-Eye's
            // stays-armed one) — Point Color's eyedropper picks exactly
            // one target per arm, mirroring the mouse tap handler in
            // `pointAndZoomOverlays`.
            document.pickPointColorTarget(pointColorID: id, normalizedX: crosshairPosition.x, normalizedY: crosshairPosition.y)
            interactionMode.disarm(.pickingPointColor(pointColorID: id))
        } else if let maskID = colorPickingMaskID {
            // D14 (IMPROVEMENTS.md): one-shot, matching Point Color's own
            // shape immediately above — the SAME call the mouse tap
            // handler in `pointAndZoomOverlays` makes.
            document.pickColorRangeTarget(maskID: maskID, normalizedX: crosshairPosition.x, normalizedY: crosshairPosition.y)
            interactionMode.disarm(.pickingColorRange(maskID: maskID))
        } else if let maskID = subjectPickingMaskID {
            // Stays armed (several subjects can be toggled), like Red-Eye's toggle above; Escape/Done disarms.
            document.toggleSubjectInstance(maskID: maskID, normalizedX: crosshairPosition.x, normalizedY: crosshairPosition.y, reportMiss: false)
        }
    }

    /// Arrow keys nudge `panOffset` by a fixed step (`0.05`, the same
    /// "fraction of `fitRect`" unit `PanOverlay`'s own drag delta already
    /// uses), through the SAME already-tested `ZoomPanGeometry.
    /// clampedPan` the mouse drag calls — no new pan math. `"0"` resets to
    /// identity, mirroring `PanOverlay`'s own double-tap-to-reset gesture
    /// exactly.
    ///
    /// Direction, confirmed deliberate (reviewer flagged for confirmation,
    /// not as a bug): pressing Right INCREASES `panOffset.width`, the same
    /// sign a rightward mouse DRAG already produces (`PanOverlay.swift`'s
    /// `dx`). That mirrors "drag the content" semantics, not the
    /// "arrow-keys-scroll-a-document" convention (where Right usually
    /// reveals content further right, the opposite sign) — chosen so
    /// keyboard panning feels like the SAME action as the mouse drag this
    /// app already has, rather than importing an external convention this
    /// app has no other precedent for.
    private func handlePanKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        if keyPress.key == "0" {
            zoomScale = ZoomPanGeometry.minZoom
            panOffset = .zero
            return .handled
        }
        let step: Double = 0.05
        let delta: CGSize
        switch keyPress.key {
        case .leftArrow: delta = CGSize(width: -step, height: 0)
        case .rightArrow: delta = CGSize(width: step, height: 0)
        case .upArrow: delta = CGSize(width: 0, height: -step)
        case .downArrow: delta = CGSize(width: 0, height: step)
        default: return .ignored
        }
        panOffset = ZoomPanGeometry.clampedPan(
            CGSize(width: panOffset.width + delta.width, height: panOffset.height + delta.height), zoom: zoomScale
        )
        return .handled
    }

    /// Resolves `selectedAspect` to an actual width:height ratio, or `nil`
    /// for freeform (no constraint).
    private var effectiveAspectRatio: Double? {
        switch selectedAspect {
        case .freeform: return nil
        case .original: return currentFitRect.map { $0.width / $0.height }
        case .custom: return customAspectRatio
        default: return selectedAspect.fixedRatio
        }
    }

    /// Sets the aspect lock and immediately reshapes the current crop rect
    /// to the largest inscribed, centered rect of that ratio — see
    /// `CropAspectMath.snappedInsets`. `.custom` first captures the
    /// CURRENT crop ratio (so re-selecting it after a freeform resize
    /// re-locks to whatever's currently shown).
    private func selectAspect(_ preset: CropAspectPreset) {
        selectedAspect = preset
        guard let fitRect = currentFitRect else { return }

        if preset == .custom {
            let width = fitRect.width * (1 - document.editState.cropInsetLeft - document.editState.cropInsetRight)
            let height = fitRect.height * (1 - document.editState.cropInsetTop - document.editState.cropInsetBottom)
            customAspectRatio = height > 0 ? width / height : 1
        }

        guard let ratio = effectiveAspectRatio else { return }
        let snapped = CropAspectMath.snappedInsets(
            top: document.editState.cropInsetTop,
            bottom: document.editState.cropInsetBottom,
            left: document.editState.cropInsetLeft,
            right: document.editState.cropInsetRight,
            targetRatio: ratio,
            containerSize: fitRect.size,
            maxInset: 0.45 // mirrors EditPipeline.kMaxCropInset / CropOverlayView.maxInset
        )
        document.editState.cropInsetTop = snapped.top
        document.editState.cropInsetBottom = snapped.bottom
        document.editState.cropInsetLeft = snapped.left
        document.editState.cropInsetRight = snapped.right
    }

    /// Resets everything in the Crop tab back to identity — Straighten,
    /// Vertical/Horizontal perspective, Scale/Stretch, Flip, the crop
    /// rectangle, and the aspect lock. A real, implementable analog to the
    /// screenshot's
    /// "Reset" button. (The tab's "Auto" button is Auto Straighten only —
    /// it sets the angle from the detected horizon and never crops; the
    /// separate "Auto Crop" button sets the crop from the current geometry.)
    private func resetCropTab() {
        // One assignment: the rotation resets through `settingStoredQuarterTurns(0)` so masks turn back with the picture.
        document.editState = document.editState.resettingCropTab()
        selectedAspect = .freeform
        customAspectRatio = nil
    }

    /// What's actually rendered on screen. While cropping, the crop insets
    /// are zeroed so the FULL image is visible (with every other edit still
    /// applied) and the user can see what the crop would cut away; the
    /// `CropOverlayView` itself reads the REAL `document.editState.cropInset*`
    /// for the rectangle it draws/drags. `document.editState` remains the
    /// single source of truth — this is a presentation-only substitution,
    /// `EditState`/`EditPipeline` are untouched.
    private var displayEditState: EditState {
        guard isCroppingActive else { return document.editState }
        var state = document.editState
        state.cropInsetTop = 0
        state.cropInsetBottom = 0
        state.cropInsetLeft = 0
        state.cropInsetRight = 0
        return state
    }

    /// The Compare feature's "original" side — same presentation-only-
    /// substitution pattern as `displayEditState` above, `document.editState`
    /// remains the single source of truth. See `EditState.comparisonOriginal()`
    /// for exactly what it resets vs. keeps.
    private var compareOriginalEditState: EditState { document.editState.comparisonOriginal() }

    /// `nil` when Compare is off (the default, unchanged single-image
    /// render path); otherwise bundles everything `ImageRenderer` needs.
    /// Compare never runs on the Crop tab (see the toolbar `Menu`'s
    /// `.disabled(...)` and the tab-change reset — it survives every tab but Crop,
    /// `EditorTab.keepsCompareAndZoom`), so
    /// `compareOriginalEditState`/`displayEditState` are never substituting
    /// for crop-editing mode at the same time.
    private var compareRenderConfig: CompareRenderConfig? {
        switch compareMode {
        case .off, .before:
            // `.before` has no compare render config: it is the single-image view (the original state is substituted by the caller).
            return nil
        case .sideBySide:
            return CompareRenderConfig(originalState: compareOriginalEditState, mode: .sideBySide)
        case .split:
            return CompareRenderConfig(
                originalState: compareOriginalEditState,
                mode: .split(orientation: splitOrientation, position: splitPosition)
            )
        }
    }

    var body: some View {
        // A SECOND split, same reasoning as `mainContent`'s own doc
        // comment below: the Paste Settings confirmation dialog pushed
        // `contentWithExportAlerts.alert(...).confirmationDialog(...)`
        // past what the compiler could type-check in reasonable time as
        // ONE expression, so `contentWithExportAlerts` is its own opaque
        // `some View`.
        //
        // Every result source (`feedbackSources`, `feedbackQueues`) reports
        // through ONE `feedbackAlert`: one inbox, one `.alert(`. A passing
        // result is a toast; anything not written is an alert that stays
        // until acknowledged, and a second alert waits for the first.
        // Stacked alert modifiers could leave one stuck when two fired
        // together, hence one modifier with many sources.
        contentWithExportAlerts
            .feedbackAlert(feedbackSources, queues: feedbackQueues) { action in
                // On the NEXT main-queue turn: the alert that carried the button may still be closing.
                if action == .openCatalogRepair { DispatchQueue.main.async { catalog.repairRequested = true } }
            }
            // Sync Settings: the confirmation is a sheet with a checkbox per group of adjustments (`PasteSyncSheet.swift`); the open
            // photo has its History step, every other target is overwritten on disk (Undo Paste in the Photo menu reverses it).
            .pasteSyncSheet(model: pasteModel, openPhotoIsTarget: { targets in
                let key = document.currentEditKey
                return key != nil && targets.contains { $0.editKey == key }
            }, onPaste: { confirmPaste($0) })
            .pasteUndoInvalidation(model: pasteModel, renameWorking: renameModel.isWorking, fileToolBusy: catalog.fileToolBusy, mergeBusy: catalog.mergeBusy)
            // Bridges these two otherwise fully-decoupled models (same
            // direction of composition as `LibraryGridView`'s own
            // `document.load(from:)` callback below) so editing a photo
            // invalidates its stale Library thumbnail instead of leaving
            // it showing the original forever.
            .onAppear {
                catalog.openVersionProvider = { document.currentEditKey.map { ($0, document.editState) } }
                catalog.flushOpenEdits = { document.flushPendingSidecarSave() }
                document.onSidecarSaved = { url in catalog.invalidateThumbnail(for: url) }
                document.onVersionSidecarSaved = { url, key in catalog.invalidateThumbnail(forVersion: key, ofFileAt: url) }
                // Smart Preview baselines record the exact bytes every app write produced (no re-read).
                document.onSidecarBytesWritten = { url, key, photo, bytes in
                    catalog.noteSidecarWritten(url: url, versionKey: key, photo: photo, bytes: bytes)
                }
                pasteModel.onSidecarBytesWritten = { url, key, bytes in
                    catalog.noteSidecarWritten(url: url, versionKey: key, bytes: bytes)
                }
                // D13: drop an armed-but-unfinished mask / Point Color from the OUTGOING photo before `load(from:)` flushes and swaps state.
                document.willSwitchPhoto = { discardUnfinishedPlaceholders() }
                // Move to Trash / Relocate Folder close the open photo first when it is part of the action (D41 follow-up).
                catalog.trash.closeEditorPhoto = { closeEditorPhotoForAction($0) }
                catalog.relocateFolder.closeEditorPhoto = { closeEditorPhotoForAction($0) }
            }
    }

    private var contentWithExportAlerts: some View {
        // Split out of `body` (into `mainContent` below) so the type checker only has to solve the alert chain against ONE
        // already-opaque `some View` type, not the whole `HSplitView` tree AND every alert simultaneously — adding an
        // `importStatusMessage` alert pushed the previously-single expression past what the compiler could type-check in
        // reasonable time (measured: this split is what fixed it).
        mainContent
            .modifier(LibraryToolSheetsModifier(
                catalog: catalog, blocked: otherSheetIsPresented, repairBlocked: otherSheetIsPresented || anyOtherSheetPresented, trashProviders: trashProviders, importCopyProviders: importCopyProviders,
                tetherProviders: tetherProviders, relocateFolderProviders: relocateFolderProviders, openTetheredPhoto: openTetheredPhoto
            ))
            .sheet(isPresented: $exportModel.isPresentingOptions) {
                ExportOptionsView(
                    exportModel: exportModel, photoCount: photosToExport.count, previewPhoto: photosToExport.first
                ) {
                    guard !renameModel.isWorking else { return }
                    exportModel.runExport(photos: photosToExport, keywordsByPhotoID: catalog.keywordNames(for: photosToExport),
                                           infoByPhotoID: catalog.infoForExport(photosToExport))
                }
            }
            .sheet(isPresented: $renameModel.isPresentingSheet) {
                RenameSheetView(model: renameModel)
            }
            .modifier(SmartPreviewConflictModifier(document: document))
            .modifier(SmartPreviewWiringModifier(document: document, catalog: catalog))
            // The Photo menu can't see the selection or the Export/Enhance state, so it only sets
            // `request`; this view performs it with its own providers, then clears it.
            .onChange(of: renameModel.request) { _, request in
                guard let request else { return }
                renameModel.request = nil
                guard !catalog.toolSheetIsBusy else { return }
                switch request {
                case .rename:
                    let photos = selectedPhotosVisibleInGrid
                    let sheetBlocks = renameModel.isPresentingSheet && renameModel.sheetIsVisible // begin() treats an invisible one as stale
                    guard closeEditorPhotoIfInBatch(paths: photos.map(\.path), canStart: !photos.isEmpty && !sheetBlocks) else { return }
                    renameModel.begin(photos: photos, catalog: catalog, providers: renameProviders)
                case .undo:
                    Task {
                        let log = await catalog.lastRenameLog()
                        guard !catalog.toolSheetIsBusy, !renameModel.isPresentingSheet else { return } // state may have changed while the log was read (a Rename request may have opened its sheet)
                        if let log, !closeEditorPhotoIfInBatch(paths: log.moves.flatMap { [$0.oldPath, $0.newPath] }, canStart: true) { return }
                        renameModel.undo(catalog: catalog, providers: renameProviders)
                    }
                }
            }
            // The menu bar cannot see `ExportModel`; mirror the one Bool it gates on (see `CatalogModel.exportActive`).
            // `initial: true`: a window closed mid-export and reopened starts with a fresh model at false, which is no CHANGE, so without it the
            // mirror would stay true and the menu bar would stay disabled.
            .onChange(of: exportModel.isPresentingOptions || exportModel.isExporting, initial: true) { _, active in catalog.exportActive = active }
            // "Undo Rename" is only offered when a batch is logged; the catalog opens asynchronously,
            // so re-check as the library loads/changes.
            .task(id: catalog.photos.count) {
                await renameModel.refreshCanUndo(catalog: catalog)
            }
            .modifier(FeedbackHostModifier(
                sheetPresented: anySheetPresented,
                activities: activityItems,
                tools: catalog.activity,
                onCancel: { kind in
                    if kind == .export { exportModel.cancelExport() }
                    if kind == .smartPreviews { catalog.cancelSmartPreviews() }
                    if kind == .tether { catalog.tether.stop() }
                }
            ))
    }

    /// The single-slot results the window's one `feedbackAlert` takes.
    private var feedbackSources: [Binding<Feedback?>] {
        [$pasteModel.feedback, $enhanceModel.feedback, $exportModel.feedback, $catalog.catalogFeedback, $renameModel.feedback]
    }

    /// The queues other models post finished results into (drained by the same `feedbackAlert`).
    private var feedbackQueues: [Binding<[Feedback]>] {
        [$catalog.postedFeedback, $document.postedFeedback]
    }

    /// What the activity strip lists: Export, Enhance, then the folder import. Copy Photos raises the import flag too when it registers its
    /// copies, so the import row is left out while it is the one running.
    private var activityItems: [ActivityItem] {
        let progress = exportModel.progress.map { (completed: $0.completed, total: $0.total) }
        return ActivityItem.strip(
            export: progress, stopping: exportModel.isCancelRequested, enhancing: enhanceModel.isEnhancing,
            importingFolders: catalog.isImporting && !catalog.importCopyBusy
        )
    }

    /// Tether…: opens a just-arrived photo in the Editor, like `Open…`. False (the photo is only selected) when that is not safe right now.
    private func openTetheredPhoto(_ url: URL) -> Bool {
        guard !cull.isActive, !document.isLoadInFlight, !renameModel.isWorking else { return false }
        showLibrary = false
        Task { await document.load(from: url) }
        return true
    }

    /// True while any sheet this view hosts is up: a macOS sheet is its own window, so a toast cannot sit above it and its clock pauses instead.
    /// Every `.sheet(` in `Sources/UI` must be listed here (`AlertSitesTests` counts them). Known gap: the folder panels (`NSOpenPanel`), which are not sheets: the clock keeps running under those.
    private var anySheetPresented: Bool {
        exportModel.isPresentingOptions || renameModel.isPresentingSheet || catalog.keywordSheetPhotoIDs != nil
            || catalog.infoSheetPhotoIDs != nil || catalog.duplicatesSheetPresented || catalog.peopleSheetPresented
            || catalog.recentlyDeletedPresented || catalog.autoStackSheetPresented || catalog.importCopySheetPresented || catalog.tetherSheetPresented
            || catalog.relocateFolderSheetPresented || catalog.catalogRepairBusy
            || pasteModel.pendingTargets != nil || document.offlineConflict != nil
    }

    /// `anySheetPresented` without the Repair Catalog sheet's own flag: what must be down before the repair sheet may be shown. Keep the two lists
    /// in step (a source pin compares them).
    private var anyOtherSheetPresented: Bool {
        exportModel.isPresentingOptions || renameModel.isPresentingSheet || catalog.keywordSheetPhotoIDs != nil
            || catalog.infoSheetPhotoIDs != nil || catalog.duplicatesSheetPresented || catalog.peopleSheetPresented
            || catalog.recentlyDeletedPresented || catalog.autoStackSheetPresented || catalog.importCopySheetPresented || catalog.tetherSheetPresented
            || catalog.relocateFolderSheetPresented
            || pasteModel.pendingTargets != nil || document.offlineConflict != nil
    }

    /// Library toolbar "People" button (its own property: `body` is at the type-checker's limit).
    private var peopleButton: some View {
        Button {
            catalog.peopleSheetRequested = true
        } label: {
            Label("People", systemImage: "person.2")
        }
        .disabled(catalog.photos.isEmpty || renameModel.isWorking || document.isLoadInFlight || otherSheetIsPresented)
        .help("Find and name the people in your photos")
    }

    /// True while any other sheet/dialog a keyword sheet could collide with is up (or a long operation runs).
    private var otherSheetIsPresented: Bool { photoActionContext.otherSheetIsPresented }

    /// The busy state the photo action menu gates on (`PhotoActionContext.otherSheetIsPresented` is the one definition of the expression above).
    /// Kept out of `body`.
    private var photoActionContext: PhotoActionContext {
        PhotoActionContext.make(
            catalog: catalog, document: document, pasteModel: pasteModel, renameModel: renameModel, cullActive: cull.isActive,
            showLibrary: showLibrary, exportActive: exportModel.isPresentingOptions || exportModel.isExporting)
    }

    /// Runs a chosen photo action; the grid adds its own open / removal hooks.
    private var photoActionPerformer: PhotoActionPerformer {
        PhotoActionPerformer(
            catalog: catalog, document: document, pasteModel: pasteModel, renameModel: renameModel, showLibrary: showLibrary,
            beginExport: { exportModel.beginExport() })
    }

    private var mainContent: some View {
        Group {
            if cull.isActive {
                CullView(model: cull, catalog: catalog, onExit: exitCulling, onOpenInEditor: openFromCulling)
            } else if showLibrary {
                libraryContent
            } else {
                editorContent
            }
        }
        .preferredColorScheme(.dark)
        // Leaving the Editor for the Library: flush any still-debounced
        // sidecar save NOW, not up to ~1s later. `LibraryGridView` is torn
        // down/recreated on every visit (see `showLibrary`'s `if/else`
        // above), so its thumbnails re-fetch immediately on appearing —
        // without this flush, a just-undone/edited photo could still be
        // mid-debounce, so its sidecar (and therefore `onSidecarSaved`'s
        // cache invalidation) wouldn't have happened yet, showing a stale
        // thumbnail until some LATER action (e.g. opening another photo)
        // happened to flush it — a real bug caught live.
        .onChange(of: showLibrary) { _, isNowShowingLibrary in
            if isNowShowingLibrary { document.flushPendingSidecarSave() }
        }
        // Opening a new photo resets `editState` (including crop) to
        // identity; return to the Adjust tab too so the crop overlay
        // doesn't linger showing a stale (now-meaningless) full-frame rect
        // over the new photo, and reset the aspect lock (a fresh photo has
        // no meaningful "current" ratio to keep enforcing).
        //
        // Keyed on `currentURL`, not `currentFileName`: two photos in
        // different folders can share a filename, in which case a filename
        // key silently skips this whole reset. Reachable now that ⌘←/⌘→ can
        // step straight between them — the Name (A–Z) sort puts identical
        // filenames adjacent.
        .onAppear { syncEditorMeta() }
        .onChange(of: document.isLoadInFlight) { _, _ in syncEditorMeta() }
        .modifier(CropAspectFollowsRotation(turns: document.editState.rotationQuarterTurns, preset: $selectedAspect, customRatio: $customAspectRatio))
        // The grid's own row for the open photo (rating changed elsewhere, a failed write's refresh, the catalog finishing loading).
        .onChange(of: openPhotoGridRow) { _, _ in syncEditorMeta() }
        .onChange(of: document.currentEditKey) { _, _ in // not currentURL: a master and its virtual copy are one URL
            syncEditorMeta()
            isHistoryPresented = false
            cropReturnTab = nil
            selectedTab = .adjust
            selectedAspect = .freeform
            customAspectRatio = nil
            interactionMode = .none
            adjustPanel.selectedMaskID = nil
            adjustPanel.selectedPointColorID = nil
            adjustPanel.selectedRetouchSpotID = nil
            tabMemory.reset()
            compareMode = .off
            splitOrientation = .vertical
            splitPosition = 0.5
            zoomScale = 1
            panOffset = .zero
        }
        // Each point tool belongs to one tab (`EditorTab.switchEffects`): a switch disarms the armed mode and clears the mask / Point
        // Color / retouch selections unless the destination tab owns them, so no overlay stays live on a tab with no way to turn it off. Compare and
        // zoom survive a switch to any tab that shows the live image (before/after while browsing looks) (zoom also survives Crop since zoom while
        // cropping, `CropZoomRules`; Compare is still turned off there, `EditorRailActionRules.canCompare` gates its entry).
        // A closed popover leaves keyboard focus nowhere: hand it back to the image pane (Escape/arrows/Delete live there). Not in
        // Library mode (the grid claims its own focus), and not when the click that dismissed the popover landed on a text field
        // — checked one run-loop turn later, once that field has taken focus (a field being edited has an `NSTextView` first
        // responder). Never carry an open popover into Library mode either (its button is gone there, so it would reopen).
        .onChange(of: isHistoryPresented) { _, presented in
            guard !presented, !showLibrary else { return }
            DispatchQueue.main.async {
                guard !showLibrary, !(NSApp.keyWindow?.firstResponder is NSTextView) else { return }
                isImagePaneFocused = true
            }
        }
        .onChange(of: showLibrary) { _, _ in isHistoryPresented = false }
        .modifier(EditorViewBridgeModifier(bridge: bridge, status: editorViewStatus, perform: { performViewCommand($0) }))
        .modifier(EditorBeforeLifecycle(compareMode: $compareMode, armedAny: armedModes.any, showLibrary: showLibrary,
                                        focusImagePane: { isImagePaneFocused = true }))
        .modifier(EditorInfoLifecycle(model: editorInfo, catalog: catalog, meta: editorMeta, editKey: document.currentEditKey, showLibrary: showLibrary,
                                      toggle: toggleEditorInfo, focusImagePane: { isImagePaneFocused = true }))
        .modifier(EditorKeywordsLifecycle(model: editorKeywords, catalog: catalog, editKey: document.currentEditKey, showLibrary: showLibrary,
                                          toggle: toggleEditorKeywords, focusImagePane: { isImagePaneFocused = true }))
        // Turning Compare on clears every armed mode and the overlay/detail selections (masks stay APPLIED — Compare is the best way
        // to see what a mask did; only the SELECTION goes). The Compare control disables itself while a mode is armed, but
        // `compareMode` is a plain `@State` this observes however it changed (reviewer-caught: this was once missing, so Point
        // Color's eyedropper could stay armed over a Side-by-Side/Split viewport whose `currentFitRect` assumption no longer holds).
        // Retouch circles are positioned against the single-image fit rect, hence cleared too.
        .onChange(of: compareMode) { _, newMode in
            if newMode != .off {
                interactionMode = .none
                adjustPanel.selectedMaskID = nil
                adjustPanel.selectedPointColorID = nil
                adjustPanel.selectedRetouchSpotID = nil
            }
        }
        .onChange(of: selectedTab) { oldTab, newTab in
            if newTab == .crop { isHistoryPresented = false } // jumping history mid-crop would fight the crop edit
            // Entering Crop records where from; leaving it any way (Done, another tab, a new photo) forgets it.
            cropReturnTab = newTab == .crop && oldTab != .crop ? oldTab : nil
            // Remember the owning tab's selection BEFORE the switch clears it (`TabMemory`: only the owner writes its entry).
            tabMemory.stash(leaving: oldTab, retouchSpotID: adjustPanel.selectedRetouchSpotID, pointColorID: adjustPanel.selectedPointColorID)
            let effects = newTab.switchEffects(armed: interactionMode)
            if effects.disarmsMode { interactionMode = .none }
            if effects.clearsMaskSelection { adjustPanel.selectedMaskID = nil }
            if effects.clearsPointColorSelection { adjustPanel.selectedPointColorID = nil }
            if effects.clearsRetouchSelection { adjustPanel.selectedRetouchSpotID = nil }
            // A Subject / Depth result that arrives after the user left the Masks tab is no longer held back: it shows at once through the
            // window's one feedback inbox, titled with its tool, so nothing is cleared here.
            if !newTab.keepsCompareAndZoom {
                compareMode = .off
                zoomScale = 1
                panOffset = .zero
            }
            // Compare cannot run on the Crop tab (`canCompare`); zoom now survives it (`CropZoomRules`).
            if newTab == .crop { compareMode = .off }
            // Returning to a tab that owns a selection brings it back if it still exists (never the mask: see `TabMemory`).
            if newTab == .retouch {
                adjustPanel.selectedRetouchSpotID = tabMemory.restoredRetouchSpotID(
                    existing: document.editState.retouchSpots.map(\.id), compareIsOff: compareMode == .off,
                    geometryAtIdentity: document.editState.isGeometryAtIdentity)
                // Zoom and pan carry over into this tab, so the remembered spot may be off screen: pan it into view exactly as a
                // sidebar pick does (an off-screen selected spot could be Deleted unseen — see `revealRetouchSpot`).
                if let restored = adjustPanel.selectedRetouchSpotID { revealRetouchSpot(restored) }
            }
            if newTab == .adjust {
                adjustPanel.selectedPointColorID = tabMemory.restoredPointColorID(existing: document.editState.pointColors.map(\.id))
            }
        }
        // A Compare-mode switch gets a fresh zoom/pan — the fit rect
        // differs between single-image, Side by Side's halves, and Split,
        // so a pan/zoom computed for one doesn't map cleanly onto another.
        // Off <-> Before keeps zoom and pan (the same detail is compared); every other switch resets them.
        .onChange(of: compareMode) { old, new in
            guard CompareViewMode.resetsZoom(from: old, to: new) else { return }
            zoomScale = 1
            panOffset = .zero
        }
        // D8 (IMPROVEMENTS.md): newly arming either point-placement mode
        // resets the keyboard crosshair to center AND grabs keyboard focus
        // for the image pane — so right after clicking "Pick White
        // Balance"/"Fix Red-Eye" in the sidebar, arrow keys work
        // immediately with no extra click needed. Deliberately fires on
        // the RISING edge only (`isArmed` true) — disarming doesn't need
        // to touch either, the crosshair simply stops being drawn.
        .onChange(of: isPickingWhiteBalance) { _, isArmed in
            if isArmed {
                crosshairPosition = CGPoint(x: 0.5, y: 0.5)
                isImagePaneFocused = true
            }
        }
        // A held Space (the Remove tool's temporary hand tool) must not outlive the tool or keyboard focus: a lost key-up would leave the
        // full-pane pan layer mounted over the spot layers. SwiftUI keeps `@FocusState` when the app/window deactivates, so those two
        // are reset explicitly as well.
        .onChange(of: retouchToolActive) { _, active in
            isSpaceHeld = RetouchZoomRules.spaceHeldAfterChange(spaceHeld: isSpaceHeld, toolActive: active || cropSpaceIsHandTool, paneFocused: isImagePaneFocused)
        }
        .onChange(of: cropSpaceIsHandTool) { _, active in
            isSpaceHeld = RetouchZoomRules.spaceHeldAfterChange(spaceHeld: isSpaceHeld, toolActive: active || retouchToolActive, paneFocused: isImagePaneFocused)
        }
        .onChange(of: isImagePaneFocused) { _, focused in
            isSpaceHeld = RetouchZoomRules.spaceHeldAfterChange(spaceHeld: isSpaceHeld, toolActive: retouchToolActive || cropSpaceIsHandTool, paneFocused: focused)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in isSpaceHeld = false }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in isSpaceHeld = false }
        // Arming Place Spots grabs image-pane focus so Delete/Escape work with no extra click.
        .onChange(of: isPlacingRetouchSpot) { _, isArmed in
            if isArmed { isImagePaneFocused = true }
        }
        // Targeted adjustment: arming grabs image-pane focus (Escape works at once); any disarm COMMITS a drag still in flight
        // (the tool switched, a tab/Compare/photo change cleared the mode), exactly like the layer's own gate closing and a photo
        // switch do, so every route gives the same outcome whichever `onChange` runs first. A no-op once the drag has ended.
        .onChange(of: targetedTool) { _, tool in
            document.endTargetedDrag()   // every change commits a drag in flight, incl. re-arming for another property
            if tool != nil { isImagePaneFocused = true }
        }
        // The pointer going up ends the drag even when `onEnded` never runs (gesture cancelled, layer removed under it).
        .onChange(of: targetedPressing) { _, pressing in
            if !pressing {
                targetedBeginSpent = false
                document.endTargetedDrag()
            }
        }
        // The layer's own gate turning false (crop, another mode, Compare, geometry changed by Undo, the fit rect vanishing)
        // ends a drag in flight and releases the cursor. Armed-but-gated-off keeps the mode; only the layer goes.
        .onChange(of: targetedLayerActive) { _, active in
            if !active {
                // (`targetedBeginSpent` is NOT reset here: it belongs to the press, and resets when the press ends.)
                document.endTargetedDrag()
                setTargetedCursor(false)
            }
        }
        // Collapsing the armed tool's section disarms it (its Stop button is hidden then).
        .onChange(of: targetedSectionOpen) { _, open in
            if !open, isTargetedArmed { interactionMode = .none }
        }
        // B&W Mix targeting means nothing once Black & White is off: disarm so no capture layer stays up with no control behind it.
        .onChange(of: document.editState.blackAndWhite) { _, isOn in
            if !isOn, targetedTool == .grayMix { interactionMode = .none }
        }
        .onChange(of: isPlacingRedEyeCorrections) { _, isArmed in
            if isArmed {
                crosshairPosition = CGPoint(x: 0.5, y: 0.5)
                isImagePaneFocused = true
            }
        }
        // Phase 7 slice 2: mirrors the two `.onChange`s above — selecting a
        // mask (a non-nil RISING edge) grabs keyboard focus for the image
        // pane, so Escape (routed in `handleImagePaneKeyPress` below) works
        // immediately with no extra click needed. No crosshair to reset
        // here (masks have no point-placement crosshair).
        //
        // Phase 7 slice 5: narrowed to overlay-owning kinds only —
        // selecting a `.luminanceRange` mask (no overlay) has nothing on
        // the image pane to justify yanking focus away from whatever
        // sidebar slider the user is about to drag.
        .onChange(of: adjustPanel.selectedMaskID) { _, newID in
            guard let newID, let mask = document.editState.masks.first(where: { $0.id == newID }) else { return }
            if hasOnImageOverlay(mask.kind) {
                isImagePaneFocused = true
            }
        }
        // Phase 7 slice 4: rising edge grabs focus (same reasoning as the
        // `selectedMaskID` `.onChange` above); every other transition is
        // the ONE place every disarm route EXCEPT photo switch (Escape,
        // natural stroke end via `onStrokeEnded`, tab switch, Compare, WB,
        // Red-Eye, selecting another mask, leaving the Masks tab)
        // funnels through, so none of those sites individually needs to
        // remember `discardUnpaintedBrushMask` — F4's whole reason for
        // `UUID?` instead of `Bool`: this closure captures `oldID`, the
        // mask that was JUST disarmed, which a bare boolean couldn't name
        // once `adjustPanel.selectedMaskID` may already point elsewhere.
        // Photo switch is a REAL, documented gap, not covered here — see
        // `discardUnpaintedBrushMask`'s own doc comment and
        // IMPROVEMENTS.md's D13 for why.
        //
        // Reviewer-caught: `AdjustTabView.addMask(kind: .brush)` calls
        // `select(mask)` (which sets `interactionMode = .none`) and
        // then `beginBrushStroke(for:)` (which writes the NEW id) in one
        // synchronous action — SwiftUI coalesces both writes into a SINGLE
        // `.onChange` invocation with `old = <previous mask>, new = <new
        // mask>`, so the intermediate `nil` is never observed and an
        // `else` branch keyed on `newID == nil` never fires. "Add Brush"
        // while a different unpainted Brush mask was already armed used to
        // leak that earlier mask forever. Fixed by discarding whenever the
        // id CHANGES at all (a no-op when `oldID` is already `nil`), not
        // only on the falling edge to `nil`.
        .onChange(of: brushPaintingMaskID) { oldID, newID in
            if oldID != newID {
                discardUnpaintedBrushMask(oldID)
            }
            if newID != nil {
                isImagePaneFocused = true
            }
        }
        // Phase 7 slice 5 (second half): the `.colorRange` analogue of the
        // `brushPaintingMaskID` `.onChange` above — same `oldID != newID`
        // (not falling-edge-to-nil) form, the exact coalescing bug slice
        // 4's reviewer caught: `addMask -> select -> beginColorPick` is
        // one synchronous action SwiftUI collapses into a single
        // `.onChange` call that would never observe an intermediate `nil`.
        //
        // D14 (IMPROVEMENTS.md): now ALSO resets the keyboard crosshair +
        // grabs focus on the rising edge, matching `pointColorPickingID`'s
        // own `.onChange` below — added once this mode gained a keyboard
        // path; previously had nothing to reset for (mouse-only).
        .onChange(of: subjectPickingMaskID) { _, newID in
            if newID != nil {
                crosshairPosition = CGPoint(x: 0.5, y: 0.5)
                isImagePaneFocused = true
            }
        }
        .onChange(of: colorPickingMaskID) { oldID, newID in
            if oldID != newID {
                discardUnpickedColorRangeMask(oldID)
            }
            if newID != nil {
                crosshairPosition = CGPoint(x: 0.5, y: 0.5)
                isImagePaneFocused = true
            }
        }
        // Point Color Slice B: same `oldID != newID` shape as
        // `colorPickingMaskID`'s own `.onChange` above (the identical
        // add->select->pick coalescing hazard), PLUS the WB/Red-Eye
        // rising-edge crosshair reset + focus grab those two `.onChange`s
        // handle separately — combined here since both concerns key off
        // the same `pointColorPickingID` change. `colorPickingMaskID`'s
        // own `.onChange` above now does the identical rising-edge reset
        // (D14, IMPROVEMENTS.md) — kept as two separate `.onChange`
        // handlers rather than merged, since each already carries its own
        // discard-if-unpicked logic keyed on its own distinct id type.
        .onChange(of: pointColorPickingID) { oldID, newID in
            if oldID != newID {
                discardUnpickedPointColor(oldID)
            }
            if newID != nil {
                crosshairPosition = CGPoint(x: 0.5, y: 0.5)
                isImagePaneFocused = true
            }
        }
        // Point Color Slice B: the `isEditingMask` analogue — Undo/Revert/
        // Apply-Preset can delete the selected instance without passing
        // through `deletePointColor`, which would otherwise leave
        // `pointColorPickingID` pointing at an instance that no longer
        // exists.
        .onChange(of: isPointColorSelected) { _, stillSelected in
            if !stillSelected {
                interactionMode.disarmPointColorPick()
            }
        }
        // Closes the same hazard `isEditingMask`'s own doc comment already
        // names one level up: Undo, Revert to Original, and Apply Preset
        // can all delete the selected mask WITHOUT passing through any
        // disarm site above — more likely to matter here than for a quick
        // handle drag, since a brush stroke can run for several seconds.
        // Without this, `brushPaintingMaskID` would keep pointing at a
        // mask that no longer exists: `canZoom` stays wrongly blocked, and
        // `BrushMaskOverlayView`'s binding into the (now-vanished) mask's
        // `brushPoints` silently no-ops on every further drag callback.
        // `colorPickingMaskID` gets the identical treatment for the
        // identical reason.
        .onChange(of: isEditingMask) { _, stillEditing in
            if !stillEditing {
                interactionMode.disarmMaskModes()
            }
        }
        // Reviewer-caught: returning to the Editor from the Library while
        // a point-placement mode is STILL armed (it survives the round
        // trip — `showLibrary` merely toggles which pane is shown, it
        // doesn't reset either boolean) doesn't re-fire the two
        // `.onChange`s above, since neither boolean itself changes across
        // that transition — so the crosshair stayed invisible (gated on
        // `isImagePaneFocused`, which the Library grid's own focus claim
        // had taken) until the user clicked the image once. Re-focusing
        // here on every return-to-Editor closes that gap; harmless when
        // neither mode is armed (nothing reads `isImagePaneFocused` then).
        .onChange(of: showLibrary) { _, isShowingLibrary in
            if !isShowingLibrary,
               isPickingWhiteBalance || isPlacingRedEyeCorrections || isEditingOverlayMask
                || isPaintingBrush || isPickingColorRange || isPickingPointColor || isPickingSubject || isTargetedArmed {
                isImagePaneFocused = true
            }
        }
        // Cull replaces the whole window, so when it ends back into the Editor (`showLibrary` is already false: no change to re-fire the
        // handler above) the image pane has lost keyboard focus and the photo keys (F, 1-5, ...) did nothing until a click. MEASURED on screen
        // 2026-12-30: F toggled Pick in a fresh Editor but not after Cull + Esc. One turn later, once the Editor is back, claim focus again.
        .onChange(of: cull.isActive) { _, active in
            guard !active, !showLibrary else { return }
            DispatchQueue.main.async {
                guard !showLibrary, !cull.isActive, !(NSApp.keyWindow?.firstResponder is NSTextView) else { return }
                isImagePaneFocused = true
            }
        }
        .toolbar {
            libraryToolbarItems.withoutToolbarBackground()
            cropDoneToolbarItem
        }
        .toolbar(cull.isActive ? .hidden : .automatic, for: .windowToolbar)
        .onAppear { configureCull() }
        .navigationTitle(cull.isActive ? "Culling" : (showLibrary ? "Library" : (document.currentFileName ?? AppInfo.name)))
    }

    /// Library-mode toggle + file-import + export/selection items, split
    /// out of `mainContent`'s `.toolbar { }` (alongside the other
    /// `*ToolbarItem`/`*ToolbarItems` properties below) purely to keep that
    /// closure's statement count low enough for the Swift type-checker —
    /// the Editor's other toolbar buttons (Undo/Redo/History/Compare/Filmstrip/Enhance) later moved into the right-hand rail
    /// (`EditorRailActions`), which is what finally kept that closure small.
    /// Compacted from one `ToolbarItem` (and one Liquid-Glass capsule) per
    /// action to two `ToolbarItemGroup`s of icon-only controls — same
    /// actions/`.disabled` logic throughout, just fewer/smaller controls.
    /// Each `Label`'s text is kept (not `.labelStyle(.iconOnly)`) so it still
    /// supplies the AX `description`/tooltip macOS already derives for
    /// toolbar buttons; it just doesn't render alongside the icon.
    @ToolbarContentBuilder
    private var libraryToolbarItems: some ToolbarContent {
        ToolbarItemGroup(placement: .automatic) {
            Button {
                showLibrary.toggle()
            } label: {
                Label(showLibrary ? "Editor" : "Library", systemImage: showLibrary ? "photo" : "square.grid.2x2")
            }
            Menu {
                ImportMenuItems(
                    catalog: catalog, document: document, renameModel: renameModel, showLibrary: $showLibrary,
                    openDisabled: renameModel.isWorking,
                    importDisabled: catalog.isRenameInProgress || catalog.importCopyBusy,
                    copyPhotosDisabled: catalog.isRenameInProgress || catalog.fileToolBusy || catalog.mergeBusy || document.isLoadInFlight)
            } label: {
                Label("Add Photos", systemImage: "plus")
            }
        }
        if showLibrary {
            ToolbarItemGroup(placement: .automatic) {
                Button {
                    exportModel.beginExport()
                } label: {
                    Label(exportButtonTitle, systemImage: "square.and.arrow.up")
                }
                .disabled(exportDisabled)
                .help(exportButtonTitle)

                Button {
                    guard !renameModel.isWorking else { return }
                    cull.begin(startingAtPath: catalog.focusedPhotoPath)
                } label: {
                    Label("Cull Photos", systemImage: "rectangle.stack")
                }
                .disabled(catalog.photos.isEmpty || renameModel.isWorking || document.isLoadInFlight)
                .help("Cull Photos (⌥⌘C) — Esc returns to the Library")

                peopleButton
            }
        }
    }

    /// Shared between the Export button's `Label` and its `.help` tooltip —
    /// same text the old text-only button showed, just no longer the only
    /// place that text is used.
    private var exportButtonTitle: String {
        // The "is anything selected AT ALL" check is the RAW
        // `catalog.selectedPhotoIDs`, deliberately matching `photosToExport`'s
        // own guard (line ~41) exactly — the title and the `.disabled` state
        // right above must agree on when to show the "Selected" form at all,
        // or a disabled button can end up reading the same as an enabled
        // "export everything" one (reviewer-caught: an all-ghost selection
        // with this check on the FILTERED set instead showed plain "Export…"
        // — indistinguishable from the truly-nothing-selected case — while
        // still disabled, with no visible reason why).
        //
        // The COUNT shown once something's selected, `selectedPhotosVisibleInGrid`
        // (IMPROVEMENTS.md D33): ghost ids (a photo toggled out of the
        // currently-viewed collection, still selected — see
        // `CatalogModel.selectedPhotos`'s own doc comment) must not inflate
        // this number past what `photosToExport` actually exports — that
        // part of the original fix stands, including the honest "(0)" an
        // all-ghost selection now shows instead of a silently wrong count.
        guard !catalog.selectedPhotoIDs.isEmpty else { return "Export…" }
        return "Export Selected (\(selectedPhotosVisibleInGrid.count))…"
    }

    @ToolbarContentBuilder
    private var cropDoneToolbarItem: some ToolbarContent {
        if selectedTab == .crop {
            ToolbarItem(placement: .automatic) {
                Button("Done") { selectedTab = EditorTab.cropDoneDestination(cameFrom: cropReturnTab) }
                    .buttonStyle(FlatButtonStyle(prominent: true))
            }
        }
    }

    /// The Library, in an `HSplitView` alongside `editorContent` (Phase 4
    /// slice 4) — a collections sidebar on the left, the thumbnail grid
    /// on the right. Opening a thumbnail (double-click, Return, Space) loads it into the editor and
    /// switches back out of Library mode.
    private var libraryContent: some View {
        HSplitView {
            CollectionSidebarView(catalog: catalog)
                .frame(minWidth: Theme.Metrics.sidebarMinWidth, idealWidth: Theme.Metrics.sidebarIdealWidth, maxWidth: Theme.Metrics.sidebarMaxWidth)
            LibraryGridView(catalog: catalog, actionContext: photoActionContext, performer: photoActionPerformer) { photo in
                // Switch to the Editor pane BEFORE the (possibly async, for
                // RAW) load completes, not after — so a RAW photo's loading
                // indicator (`document.isLoadingImage`) is actually visible
                // instead of the user staring at an unchanged Library grid
                // during the gap.
                // Never load a photo while a rename/undo is moving files (it could read "no sidecar"
                // in the temp window and then save edits to a path that is about to vanish).
                guard !renameModel.isWorking else { return }
                showLibrary = false
                Task {
                    await catalog.ensureAccessActive(forPhotoAt: photo.path)
                    await document.load(photo: photo)
                }
            }
            .appKeys { handleAppKey($0) }
            if isInfoPanelVisible {
                LibraryInfoPanelView(catalog: catalog, actionContext: photoActionContext)
                    .frame(minWidth: Theme.Metrics.adjustPanelMinWidth, idealWidth: Theme.Metrics.adjustPanelMinWidth, maxWidth: Theme.Metrics.adjustPanelMaxWidth)
            }
        }
        // Catches the app keys that bubble up from the sidebar or the filter bar (the grid's own handler calls `handleAppKey` first).
        .onKeyPress { keyPress in handleAppKey(keyPress) }
    }

    /// The single-photo editor — unchanged from before the Library grid was added, just extracted out of `mainContent` so
    /// `mainContent` can switch between this and `LibraryGridView`.
    private var editorContent: some View {
        VStack(spacing: 0) {
            editorSplitView
            if isFilmstripVisible {
                EditorFilmstripView(catalog: catalog, currentURL: document.currentURL, currentEditKey: document.currentEditKey) { photo in
                    guard !renameModel.isWorking else { return }
                    Task {
                        await catalog.ensureAccessActive(forPhotoAt: photo.path)
                        await document.load(photo: photo)
                    }
                }
            }
        }
        // Catches the app keys that bubble up from the sidebar, a focused slider, the tone curve or the wheel (the image pane's own
        // handler calls `handleAppKey` first). Whether a press bubbles through `HSplitView` is a by-eye check.
        .onKeyPress { keyPress in handleAppKey(keyPress) }
    }

    /// Which point tools are armed (the Compare rules and the Before key read it).
    private var armedModes: EditorRailActionRules.ArmedModes {
        EditorRailActionRules.ArmedModes(
            whiteBalance: isPickingWhiteBalance, redEye: isPlacingRedEyeCorrections, colorRange: isPickingColorRange,
            pointColor: isPickingPointColor, subject: isPickingSubject, retouchSpot: isPlacingRetouchSpot,
            targeted: isTargetedArmed)
    }

    /// The rail's second group (Undo / Redo / Revert / History / Compare / Filmstrip / Enhance) with its availability rules
    /// (`EditorRailActionRules`) fed from this view's armed-tool state. Extracted: this file's type-checker ceiling.
    private var editorRailActions: some View {
        let hasImage = document.currentImage != nil
        let armed = armedModes
        return EditorRailActions(
            document: document, compareMode: $compareMode, splitOrientation: $splitOrientation,
            isHistoryPresented: $isHistoryPresented, isFilmstripVisible: $isFilmstripVisible,
            canCompare: EditorRailActionRules.canCompare(hasImage: hasImage, isCropping: isCroppingActive, armed: armed),
            canEnhance: EditorRailActionRules.canEnhance(
                hasImage: hasImage, isLoadInFlight: document.isLoadInFlight, isEnhancing: enhanceModel.isEnhancing,
                isRenameWorking: renameModel.isWorking) && document.featureReason(.enhance) == nil,
            onEnhance: {
                // Snapshotted synchronously: `enhance` reads exactly what is on screen now, including an edit still inside its
                // debounce window.
                guard !renameModel.isWorking else { return }
                enhanceModel.enhance(sourceURL: document.currentURL, editState: document.editState, catalog: catalog)
            },
            enhanceReason: document.featureReason(.enhance))
    }

    /// The Editor's image pane + control sidebar — unchanged from before
    /// D1(b) added the filmstrip below it, just extracted so `editorContent`
    /// can wrap it in a `VStack` alongside `EditorFilmstripView`.
    private var editorSplitView: some View {
        HStack(spacing: 0) {
            editorPanes
            EditorToolRail(selectedTab: $selectedTab) { editorRailActions }
        }
    }

    /// Shown over the empty image pane while no photo is open (and none is loading).
    @ViewBuilder
    private var noPhotoHint: some View {
        if document.currentImage == nil, !document.isLoadingImage, !document.isLoadInFlight {
            EditorNoPhotoView { showLibrary = true }
        }
    }

    /// The image pane and the control sidebar (the rail sits beside them, outside the split view).
    private var editorPanes: some View {
        HSplitView {
            VStack(spacing: 0) {
                GeometryReader { proxy in
                    ZStack {
                        MetalImageView(
                            image: document.currentImage, editState: compareMode == .before ? compareOriginalEditState : displayEditState, compare: compareRenderConfig,
                            zoomScale: zoomScale, panOffset: panOffset, zoomEnabled: canZoom,
                            onScrollZoom: { fraction, delta in handleScrollZoom(paneFraction: fraction, delta: delta) },
                            onMagnifyZoom: { fraction, magnification in handleMagnifyZoom(paneFraction: fraction, magnification: magnification) },
                            hdrPreview: hdrPreviewOn
                        )
                        // `ImageRenderer.draw` returns early without an image and never clears the drawable, so after Close Photo / a
                        // rename-close the closed photo's last frame would stay on screen behind the "No photo open" hint (seen live
                        // 2026-12-24). With nothing open the canvas is hidden instead.
                        .opacity(document.currentImage == nil ? 0 : 1)
                        // Covers the async gap while a RAW photo's one-time
                        // `RawDecoder.materialize` is in flight (see
                        // `ImageDocumentModel.isLoadingImage`'s doc comment)
                        // — without this, that gap reads as a second freeze
                        // rather than as "working."
                        if document.isLoadingImage {
                            ProgressView("Decoding RAW photo…")
                                .padding(Theme.Space.px24)
                                .solidPanel(cornerRadius: Theme.Radius.px12)
                        }
                        noPhotoHint
                        // D8 (IMPROVEMENTS.md): extracted out of this
                        // `ZStack` (Crop/WB/Red-Eye/CompareDivider/Pan×1-2,
                        // now plus the keyboard crosshair) specifically to
                        // keep the `ZStack`'s OWN literal small — this file
                        // has hit real Swift type-checker failures from
                        // exactly this shape before (see `mainContent`'s
                        // own doc comment);
                        // "extract into a named sub-property" is the
                        // established fix here, applied proactively rather
                        // than after a 7th branch actually broke the build.
                        pointAndZoomOverlays
                    }
                    .frame(width: proxy.size.width, height: proxy.size.height)
                    .onAppear { containerSize = proxy.size }
                    .onChange(of: proxy.size) { _, newSize in containerSize = newSize }
                    .overlay(alignment: .bottomTrailing) {
                        if zoomScale > 1 {
                            ZoomPercentageHUD(zoomScale: zoomScale, oneToOne: oneToOneZoom, onToggle: canZoom && !isCroppingActive ? { performViewCommand(.toggleActualPixels) } : nil)
                        }
                    }
                    .modifier(BeforeChipOverlay(compareMode: compareMode))
                    // D8 (IMPROVEMENTS.md): the Editor's first
                    // `.focusable()`/`.onKeyPress` — see
                    // `isImagePaneFocused`'s own doc comment for why this,
                    // not `MetalImageView`'s `NSEvent` scroll monitor, is
                    // the right tool. `.simultaneousGesture` (not `.gesture`
                    // or `.onTapGesture`) so a click anywhere in the pane
                    // reclaims focus WITHOUT intercepting the
                    // `SpatialTapGesture`/`DragGesture` already attached to
                    // whichever overlay is conditionally present inside
                    // `pointAndZoomOverlays` — mirrors D4's own
                    // click-reclaims-grid-focus fix, but this is the first
                    // time that composition is tried against SPATIAL
                    // gestures rather than `Button` taps; live-verify this
                    // specifically, not just review it.
                    .focusable()
                    .focusEffectDisabled()
                    .focused($isImagePaneFocused)
                    .onKeyPress { keyPress in handleImagePaneKeyPress(keyPress) }
                    // Space = the temporary hand tool, only while the Remove tool is active (elsewhere it keeps its normal meaning). A
                    // separate handler: `handleImagePaneKeyPress` is `.down`/`.repeat` only and its Escape paths assume that.
                    // `.repeat` is included and swallowed: left to fall through, key repeat would beep for as long as Space is held.
                    .onKeyPress(keys: [.space], phases: [.down, .repeat, .up]) { keyPress in
                        guard RetouchZoomRules.spaceIsHandTool(toolActive: retouchToolActive) || cropSpaceIsHandTool else { return .ignored }
                        isSpaceHeld = keyPress.phase != .up
                        return .handled
                    }
                    .simultaneousGesture(TapGesture().onEnded { isImagePaneFocused = true })
                    // Reviewer-caught: a focusable view with no
                    // accessibility label announces nothing when tabbed/
                    // VoiceOver-navigated to — a bare "image" is still
                    // better than silence, and names the one state
                    // (armed point-placement) where this pane's keyboard
                    // behavior actually changes. `children: .contain` (not
                    // the default, which would let this label override
                    // whatever a descendant already announces) —
                    // reviewer-caught: `CompareDividerOverlay` builds its
                    // OWN named, adjustable accessibility element inside
                    // this same subtree; without `.contain`, that would
                    // get shadowed into announcing "Image" instead of
                    // "Compare divider".
                    .accessibilityElement(children: .contain)
                    .accessibilityLabel(
                        isPickingWhiteBalance ? "White balance picker"
                            : isPlacingRedEyeCorrections ? "Red-eye placement"
                            : isPaintingBrush ? "Brush painting"
                            : isPickingColorRange ? "Color range picker"
                            : isPickingSubject ? "Subject picker"
                            : isPlacingRetouchSpot ? "Spot placement"
                            : isTargetedArmed ? "Targeted adjustment"
                            : isPickingPointColor ? "Point color picker"
                            // Phase 7 slice 5: narrowed to overlay-owning
                            // kinds — with no overlay, nothing about the
                            // PANE itself changed, so announcing "Mask
                            // editing" here would be inaccurate.
                            : isEditingOverlayMask ? "Mask editing" : "Image"
                    )
                }
                // Toasts and the activity strip centre on the photo, above the rating bar.
                .feedbackArea()
                SmartPreviewBanner(document: document)
                editorRatingBar
            }
            .frame(minWidth: 480, minHeight: 360)
            .layoutPriority(1)

            editControls
                // `minWidth` bumped 260 -> 360, not `idealWidth` — user-
                // caught via two side-by-side fresh-launch screenshots
                // (identical collapsed sidebar width whether or not a
                // photo was loaded) that bumping `idealWidth` alone
                // (300 -> 340 -> 360, two prior attempts) had NO visible
                // effect on `HSplitView`'s actual cold-start pane width.
                // `HSplitView` on macOS is backed by real `NSSplitView`/
                // `NSSplitViewController` machinery whose initial-layout
                // algorithm does not appear to honor a nested `.frame`'s
                // `idealWidth` hint the way `HStack`/`VStack` would —
                // `minWidth` is a genuine hard floor instead, so it's the
                // only lever that reliably determines the cold-start
                // width. 360 was the value the user separately confirmed
                // (by manually dragging the divider) doesn't clip Color
                // Grading's caption/labels; `maxWidth` bumped 380 -> 420
                // to keep some manual resize headroom above the new floor.
                // 2026-11-05: the floor is now 300 / 380 (Theme.Metrics) because the panel took about half of a small window. 360 was
                // needed only because the segmented pickers (Color Grading's four-way picker overflowed at a bare 300 and shifted the
                // whole panel left); they are `.controlSize(.small)` now. Live-checked in a throwaway Release app at window widths
                // 837 / 1100 / 1440 pt: every Edit-tab section and the Looks, Retouch (empty), Red-eye, Masks (one radial mask) and Crop tabs.
                // Not checked: Retouch with spots placed, Point Color instance detail, the Info popover.
                .frame(minWidth: Theme.Metrics.adjustPanelMinWidth, maxWidth: Theme.Metrics.adjustPanelMaxWidth)
        }
    }

    /// Extracted out of `editorSplitView`'s `ZStack` — see that call
    /// site's own doc comment for why (this file's recurring Swift
    /// type-checker ceiling). Behavior-preserving for the five overlays
    /// that lived directly in the `ZStack` before D8 (Crop/WB/Red-Eye/
    /// CompareDivider/Pan×1-2); the keyboard crosshair (D8, IMPROVEMENTS.md)
    /// is the only genuinely new branch.
    @ViewBuilder
    private var pointAndZoomOverlays: some View {
        // Fit against the ACTUAL displayed extent (post-straighten/
        // perspective, crop-zeroed), not the raw `image.extent`. Every
        // feature before Straighten preserved extent exactly, so those
        // were equal by coincidence; Straighten grows the extent
        // (measured +padding from resampling), so this distinction is
        // load-bearing — using the raw extent here would misalign the
        // overlay against a straightened photo. (Perspective correction,
        // added later, was verified to preserve extent exactly since its
        // corners only move inward — it doesn't newly exercise this path,
        // but this computation still correctly reflects whatever extent
        // the pipeline actually produces.) Building the filter graph to
        // read `.extent` is cheap (Core Image doesn't render pixels for
        // it). `currentFitRect` is shared with the aspect-picker action in
        // the sidebar (outside the `GeometryReader`'s own scope), via
        // `containerSize`.
        let cropPan = CropZoomRules.panLayer(canZoom: canZoom, zoomScale: zoomScale, compareIsSplit: compareMode == .split,
                                             spaceHeld: isSpaceHeld)
        if isCroppingActive, let fitRect = currentFitRect {
            // Below the crop overlay: only drags the overlay leaves alone (outside the crop rect and its handles) pan.
            if cropPan == .belowOverlay {
                PanOverlay(fitRect: fitRect, grabRect: CGRect(origin: .zero, size: containerSize), zoomScale: $zoomScale, panOffset: $panOffset)
            }
            CropOverlayView(
                fitRect: CropZoomRules.overlayRect(fitRect: fitRect, zoom: zoomScale, pan: panOffset,
                                                   paneBounds: CGRect(origin: .zero, size: containerSize)),
                cropInsetTop: $document.editState.cropInsetTop,
                cropInsetBottom: $document.editState.cropInsetBottom,
                cropInsetLeft: $document.editState.cropInsetLeft,
                cropInsetRight: $document.editState.cropInsetRight,
                aspectRatio: effectiveAspectRatio
            )
            // A rotation (button, undo, import) mid-drag would leave the overlay's start-of-drag insets stale: a new identity
            // per turn count recreates the view, which ends any drag in progress.
            .id(document.editState.rotationQuarterTurns)
            // A zoomed overlay extends past the pane: confine it (and its hit areas) to the pane.
            .frame(width: containerSize.width, height: containerSize.height)
            .clipped()
            // Space held: the hand tool grabs drags anywhere, over the handles too.
            if cropPan == .aboveOverlay {
                PanOverlay(fitRect: fitRect, grabRect: CGRect(origin: .zero, size: containerSize), zoomScale: $zoomScale, panOffset: $panOffset)
            }
        }
        // WB eyedropper tap-capture. Gated on `!isCroppingActive` (on top
        // of `isPickingWhiteBalance` itself only ever being armable from
        // the Adjust tab — see the `.onChange(of: selectedTab)` above) so
        // this and `CropOverlayView`'s own drag gestures above can never
        // both be live at once.
        if isPickingWhiteBalance, !isCroppingActive, let fitRect = currentFitRect {
            Color.clear
                .contentShape(Rectangle())
                .frame(width: fitRect.width, height: fitRect.height)
                .position(x: fitRect.midX, y: fitRect.midY)
                .onHover { inside in
                    if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
                }
                .gesture(
                    SpatialTapGesture(coordinateSpace: .local).onEnded { tap in
                        let normalizedX = tap.location.x / fitRect.width
                        let normalizedY = tap.location.y / fitRect.height
                        document.pickWhiteBalance(normalizedX: normalizedX, normalizedY: normalizedY)
                        // D8 (IMPROVEMENTS.md): keeps the keyboard
                        // crosshair in sync with the mouse — see
                        // `crosshairPosition`'s own doc comment. Harmless
                        // that this mode disarms right below (the NEXT
                        // arm resets to center anyway); kept for symmetry
                        // with Red-Eye's own sync, which genuinely needs
                        // it since that mode does NOT auto-disarm.
                        crosshairPosition = CGPoint(x: normalizedX, y: normalizedY)
                        interactionMode.disarm(.pickingWhiteBalance)
                    }
                )
                // D6 (IMPROVEMENTS.md): a spatial tap-anywhere-on-the-image
                // gesture has no non-mouse equivalent — but UNLIKE when
                // this comment was written, one now exists (D8's keyboard
                // crosshair, `handleImagePaneKeyPress` below); left hidden
                // anyway since this specific `Color.clear` capture surface
                // itself is still mouse-only and still vends no meaningful
                // accessibility content of its own.
                .accessibilityHidden(true)
        }
        // Red-Eye correction markers/tap-capture. Gated on
        // `!isCroppingActive` and `!isPickingWhiteBalance` (on top of
        // `isPlacingRedEyeCorrections` itself only ever being armable from
        // the Red-Eye tab) so only one of the three point-interaction modes
        // can ever be live at once. UNLIKE the WB eyedropper, a tap does
        // NOT disarm this mode — see `isPlacingRedEyeCorrections`'s own
        // doc comment.
        if isPlacingRedEyeCorrections, !isCroppingActive, !isPickingWhiteBalance,
           let fitRect = currentFitRect {
            RedEyeOverlayView(
                fitRect: fitRect, points: $document.editState.redEyePoints,
                // D8 (IMPROVEMENTS.md): see `crosshairPosition`'s own doc
                // comment — this mode does NOT auto-disarm on tap, so
                // staying in sync genuinely matters (switching to arrow
                // keys after a mouse-placed point should continue from
                // there, not snap back to center).
                onTap: { crosshairPosition = $0 }
            )
        }
        // Phase 7 slice 2: the selected mask's resize/move handles. Gated
        // on ALL THREE earlier modes, on top of `isEditingMask` itself only
        // ever being armable from the Masks tab — same cumulative-
        // exclusion discipline as the Red-Eye branch above (each new mode
        // re-checks every earlier one; earlier modes never gain a
        // predicate about this one — mutual exclusion is enforced by
        // disarming at the ARM site instead, see `AdjustTabView.select`/
        // the WB/Red-Eye buttons). A capture layer, so it's placed BEFORE
        // the keyboard crosshair below — that overlay must always draw on
        // top of whichever capture layer is active.
        //
        // Phase 7 slice 3 Session B: kind-switched — `.radial` gets
        // `MaskOverlayView` (slice 2), `.linear` gets
        // `LinearMaskOverlayView` (this session), under the SAME shared
        // guards either way. `isEditingMask`/`canZoom`/`handleMaskKeyPress`/
        // every `.onChange` disarm site are all kind-agnostic (verified by
        // reading each one, not assumed) — both kinds now behave
        // identically for zoom-blocking, focus-grab, and Escape, since
        // both have their own `currentFitRect`-positioned overlay.
        //
        // Phase 7 slice 5: gate narrowed to `isEditingOverlayMask` — a
        // selected `.luminanceRange` mask has no overlay to draw here at
        // all (see the required, but practically unreachable given this
        // gate, `case .luminanceRange` arm below — a compile-time
        // tripwire, not dead code the gate makes pointless: the switch
        // itself must stay exhaustive so a FUTURE overlay-less kind can't
        // silently fall through some OTHER, less careful gate).
        if isEditingOverlayMask, !isCroppingActive, !isPickingWhiteBalance, !isPlacingRedEyeCorrections,
           let id = adjustPanel.selectedMaskID,
           let maskBinding = $document.editState.mask(id: id),
           let fitRect = currentFitRect {
            switch maskBinding.wrappedValue.kind {
            case .radial:
                MaskOverlayView(
                    fitRect: fitRect,
                    centerX: maskBinding.centerX, centerY: maskBinding.centerY,
                    radiusX: maskBinding.radiusX, radiusY: maskBinding.radiusY,
                    rotationDegrees: maskBinding.wrappedValue.rotationDegrees,
                    feather: maskBinding.wrappedValue.feather
                )
            case .linear:
                LinearMaskOverlayView(
                    fitRect: fitRect,
                    centerX: maskBinding.centerX, centerY: maskBinding.centerY,
                    width: maskBinding.width,
                    rotationDegrees: maskBinding.wrappedValue.rotationDegrees
                )
            case .brush:
                // Phase 7 slice 4: unlike the two branches above, this
                // overlay ALSO gates on `brushPaintingMaskID == id` — a
                // placed Brush stroke has NO persistent editing overlay
                // (no handles once painting ends, see `Mask.brushPoints`'s
                // own doc comment), so there's nothing to draw here for a
                // merely-selected-but-not-currently-painting Brush mask.
                if brushPaintingMaskID == id {
                    BrushMaskOverlayView(
                        fitRect: fitRect,
                        points: maskBinding.brushPoints,
                        brushSize: maskBinding.wrappedValue.brushSize,
                        onStrokeEnded: { interactionMode.disarm(.paintingBrush(maskID: id)) }
                    )
                }
            case .luminanceRange, .colorRange, .subject, .depthRange:
                // Phase 7 slice 5: no on-image overlay for either kind —
                // see `isEditingOverlayMask`'s own doc comment. This branch
                // is unreachable in practice (the surrounding `if` already
                // gates on `isEditingOverlayMask`, which is false for both
                // kinds), but the switch must stay exhaustive regardless —
                // the same compile-time tripwire `maskKindIcon`/
                // `maskKindLabel` already rely on to catch a FUTURE kind
                // silently falling through.
                EmptyView()
            }
        }
        // The Place Spots layer: every spot as a thin circle, and — while the tool is armed — the pointer capture that adds or selects
        // spots. BELOW the selected spot's handles (drawn after it), so a press on those wins.
        if showsRetouchSpots, let fitRect = currentFitRect {
            RetouchSpotsOverlay(
                // Where the picture is actually DISPLAYED: the zoomed, panned rect (the fit rect at fit size).
                fitRect: ZoomPanGeometry.displayedRect(fitRect: fitRect, zoom: zoomScale, pan: panOffset),
                paneSize: containerSize,
                spots: document.editState.retouchSpots,
                candidates: document.detectedDust,
                selectedID: isEditingRetouchSpot ? adjustPanel.selectedRetouchSpotID : nil,
                isArmed: isPlacingRetouchSpot,
                defaultRadius: adjustPanel.retouchNewSpotRadius,
                onSelect: { selectRetouchSpotOnImage($0) },
                onPlace: { position, radius, sized in placeRetouchSpot(at: position, radius: radius, sized: sized) }
            )
        }
        // Spot removal: the selected spot's on-image circles (spot + dashed source) and radius handle, identity geometry only. Gated
        // against every armed point-interaction mode like the mask overlay above.
        if isEditingRetouchSpot, !isPickingWhiteBalance, !isPlacingRedEyeCorrections, !isPickingColorRange,
           !isPickingPointColor, !isPaintingBrush,
           let id = adjustPanel.selectedRetouchSpotID,
           let spotBinding = $document.editState.retouchSpot(id: id),
           let fitRect = currentFitRect {
            RetouchOverlayView(fitRect: ZoomPanGeometry.displayedRect(fitRect: fitRect, zoom: zoomScale, pan: panOffset),
                               paneSize: containerSize, spot: spotBinding, onRadiusCommitted: { adjustPanel.retouchNewSpotRadius = $0 })
        }
        // Phase 7 slice 5 (second half): the Color Range eyedropper's
        // tap-capture layer — mirrors the WB eyedropper's own capture
        // layer above almost exactly (same `Color.clear`/crosshair-cursor/
        // `SpatialTapGesture` shape), gated on the same cumulative-
        // exclusion discipline every later mode in this function already
        // follows. One structural difference from WB: this resolves the
        // target mask by IDENTITY at commit time (mirrors `MaskBinding`'s
        // own discipline — Undo/Revert/Apply-Preset could delete the mask
        // mid-pick) and writes into that SPECIFIC mask via
        // `document.pickColorRangeTarget(maskID:normalizedX:normalizedY:)`,
        // rather than a shared global field. D14 (IMPROVEMENTS.md): now
        // ALSO syncs `crosshairPosition` on a mouse tap, matching Point
        // Color's own tap handler below — the direct analogue of the real
        // D4 bug (a keypress after a mouse click silently acting on a
        // stale position) now that this mode has a keyboard path too.
        if isPickingColorRange, !isCroppingActive, !isPickingWhiteBalance, !isPlacingRedEyeCorrections,
           !isPaintingBrush, let maskID = colorPickingMaskID, let fitRect = currentFitRect {
            Color.clear
                .contentShape(Rectangle())
                .frame(width: fitRect.width, height: fitRect.height)
                .position(x: fitRect.midX, y: fitRect.midY)
                .onHover { inside in
                    if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
                }
                .gesture(
                    SpatialTapGesture(coordinateSpace: .local).onEnded { tap in
                        let normalizedX = tap.location.x / fitRect.width
                        let normalizedY = tap.location.y / fitRect.height
                        document.pickColorRangeTarget(maskID: maskID, normalizedX: normalizedX, normalizedY: normalizedY)
                        crosshairPosition = CGPoint(x: normalizedX, y: normalizedY)
                        interactionMode.disarm(.pickingColorRange(maskID: maskID))
                    }
                )
                .accessibilityHidden(true)
        }
        // Click-on-image subject picking: a red tint of the INCLUDED subjects plus a PERSISTENT tap-capture layer (it
        // stays armed so several subjects can be toggled; Escape or the panel's Done button disarms). Adjust-tab only —
        // `currentFitRect` uses the display state, which zeroes crop while cropping, so a click in crop mode would map
        // against the uncropped frame (`!isCroppingActive`, like every other picker).
        if isPickingSubject, !isCroppingActive, let maskID = subjectPickingMaskID, let fitRect = currentFitRect {
            SubjectMaskTintOverlay(document: document, maskID: maskID, fitRect: fitRect)
                .id(maskID) // a different armed mask is a different overlay, whatever else is unchanged
            Color.clear
                .contentShape(Rectangle())
                .frame(width: fitRect.width, height: fitRect.height)
                .position(x: fitRect.midX, y: fitRect.midY)
                .onHover { inside in
                    if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
                }
                .gesture(
                    SpatialTapGesture(coordinateSpace: .local).onEnded { tap in
                        let normalizedX = tap.location.x / fitRect.width
                        let normalizedY = tap.location.y / fitRect.height
                        document.toggleSubjectInstance(maskID: maskID, normalizedX: normalizedX, normalizedY: normalizedY, reportMiss: false)
                        crosshairPosition = CGPoint(x: normalizedX, y: normalizedY)
                    }
                )
                .accessibilityHidden(true)
        }
        depthSelectionOverlay
        // Targeted adjustment: a drag-capture layer over the photo. Mirrors the Point Color layer's gating (cumulative exclusion of
        // every other armed mode) plus identity geometry, which the exact stage-input sampling needs. The press point chooses the
        // control (sampled ONCE, in `beginTargetedDrag`); the vertical drag distance over the pane height sets the value.
        if targetedLayerActive, let tool = targetedTool, let fitRect = currentFitRect {
            Color.clear
                .contentShape(Rectangle())
                .frame(width: fitRect.width, height: fitRect.height)
                .position(x: fitRect.midX, y: fitRect.midY)
                .onHover { inside in setTargetedCursor(inside) }
                .onDisappear { setTargetedCursor(false) }
                .gesture(
                    DragGesture(minimumDistance: 0, coordinateSpace: .local)
                        // `onEnded` does NOT run when the gesture is cancelled or its view is removed; this state resets in
                        // every case, and its falling edge (see the `onChange` below) ends the drag.
                        .updating($targetedPressing) { _, pressing, _ in pressing = true }
                        .onChanged { drag in
                            if !document.isTargetedDragActive {
                                // AT MOST ONE begin per press, whether it succeeded or was refused: a drag ended from outside
                                // (another edit, a disarm) while the mouse is still down must not restart, re-sample the
                                // already-dragged values and apply the full delta again. Reset only when the press ends.
                                guard !targetedBeginSpent else { return }
                                targetedBeginSpent = true
                                // Both are top-down fractions of the fit rect, like every other sampler call here.
                                guard document.beginTargetedDrag(
                                    tool: tool, normalizedX: drag.startLocation.x / fitRect.width,
                                    normalizedY: drag.startLocation.y / fitRect.height) else { return }
                            }
                            document.updateTargetedDrag(delta: TargetedAdjustmentMath.delta(
                                upwardDrag: drag.startLocation.y - drag.location.y, paneHeight: Double(containerSize.height)))
                        }
                        .onEnded { _ in
                            targetedBeginSpent = false
                            document.endTargetedDrag()
                        }
                )
                .accessibilityHidden(true)
        }
        // Point Color Slice B: this eyedropper's tap-capture layer —
        // mirrors the WB eyedropper's own capture layer above almost
        // exactly (same `Color.clear`/crosshair-cursor/`SpatialTapGesture`
        // shape, same one-shot auto-disarm, same keyboard-crosshair sync).
        // The Color Range eyedropper's own tap-capture layer above now has
        // this exact same keyboard-crosshair sync too (D14, IMPROVEMENTS.md
        // — closed for that kind the same way, rather than leaving a third
        // instance of the gap open). Resolves the target instance by
        // IDENTITY at commit time (mirrors `PointColorBinding`'s own
        // discipline — Undo/Revert/Apply-Preset could delete the instance
        // mid-pick),
        // same as the Color Range branch above.
        if isPickingPointColor, !isCroppingActive, !isPickingWhiteBalance, !isPlacingRedEyeCorrections,
           !isPaintingBrush, !isPickingColorRange, let id = pointColorPickingID, let fitRect = currentFitRect {
            Color.clear
                .contentShape(Rectangle())
                .frame(width: fitRect.width, height: fitRect.height)
                .position(x: fitRect.midX, y: fitRect.midY)
                .onHover { inside in
                    if inside { NSCursor.crosshair.push() } else { NSCursor.pop() }
                }
                .gesture(
                    SpatialTapGesture(coordinateSpace: .local).onEnded { tap in
                        let normalizedX = tap.location.x / fitRect.width
                        let normalizedY = tap.location.y / fitRect.height
                        document.pickPointColorTarget(pointColorID: id, normalizedX: normalizedX, normalizedY: normalizedY)
                        crosshairPosition = CGPoint(x: normalizedX, y: normalizedY)
                        interactionMode.disarm(.pickingPointColor(pointColorID: id))
                    }
                )
                .accessibilityHidden(true)
        }
        // D8 (IMPROVEMENTS.md): the keyboard-driven crosshair itself —
        // only while a point-placement mode is armed AND the pane holds
        // keyboard focus (so it doesn't linger on screen after focus
        // moves to a sidebar control). Rendered ABOVE all four tap-capture
        // layers above (WB/Red-Eye/Point-Color/Color-Range, later in the
        // `ZStack` = on top), same z-ordering `RedEyeOverlayView`'s own
        // persistent markers use.
        if isImagePaneFocused, let fitRect = currentFitRect {
            if isPickingWhiteBalance, !isCroppingActive {
                EditorCrosshairOverlay(fitRect: fitRect, normalizedPosition: crosshairPosition, tint: .white)
            } else if isPlacingRedEyeCorrections, !isCroppingActive {
                EditorCrosshairOverlay(fitRect: fitRect, normalizedPosition: crosshairPosition, tint: .yellow)
            } else if isPickingPointColor, !isCroppingActive {
                EditorCrosshairOverlay(fitRect: fitRect, normalizedPosition: crosshairPosition, tint: .cyan)
            } else if isPickingSubject, !isCroppingActive {
                EditorCrosshairOverlay(fitRect: fitRect, normalizedPosition: crosshairPosition, tint: .orange)
            } else if isPickingColorRange, !isCroppingActive {
                // D14 (IMPROVEMENTS.md): a distinct tint from every other
                // picker (white/yellow/cyan already taken) so it's visually
                // unambiguous which mode is armed.
                EditorCrosshairOverlay(fitRect: fitRect, normalizedPosition: crosshairPosition, tint: .green)
            }
        }
        // Compare Split's draggable divider. `compareMode` can only be
        // non-`.off` with no WB-eyedropper/Red-Eye-placement mode armed —
        // belt-and-braces enforced BOTH by the rail Compare entry's own
        // `.disabled(...)` (`EditorRailActionRules.canCompare`) (gates on `isPickingWhiteBalance`/
        // `isPlacingRedEyeCorrections`) AND by arming either one calling
        // `onEnterPointPickingMode()`, which sets `compareMode = .off`.
        // A selected MASK is a separate case — the Menu's `.disabled(...)`
        // does NOT gate on `isEditingMask` at all: Compare is
        // intentionally left enabled with a mask selected (see
        // IMPROVEMENTS.md's D10 note and slice 2 Session B's own
        // write-up — "the best way to see what a mask did"), so
        // `isEditingMask && compareMode == .split` is reachable in
        // principle. For an OVERLAY-OWNING mask kind (`.radial`/`.linear`/
        // `.brush`) it doesn't overlap in practice because the OTHER
        // direction is covered instead: selecting one
        // (`AdjustTabView.select(_:)`) calls `onEnterPointPickingMode()`,
        // forcing `compareMode = .off`, and the editor-level
        // `.onChange(of: compareMode)` clears `selectedMaskID` the moment
        // `compareMode` becomes non-`.off` again — so the two states stay
        // mutually exclusive by construction, not because either
        // overlay's real estate is walled off from the other.
        //
        // Phase 7 slice 5 changed this to be genuinely ONE-DIRECTIONAL for
        // `.luminanceRange` (no overlay): `select(_:)` no longer calls
        // `onEnterPointPickingMode()` for this kind (see that function's
        // own doc comment), so selecting a `.luminanceRange` mask no
        // longer forces Compare off — `isEditingMask && compareMode ==
        // .split` is now a REAL, reachable combination for this kind, not
        // just a theoretical one. This is deliberate and safe: no overlay
        // is drawn for this kind (see `isEditingOverlayMask`), so nothing
        // competes with `CompareDividerOverlay` below for the same screen
        // real estate. the editor-level `.onChange(of:
        // compareMode)` still unconditionally clears `selectedMaskID` the
        // other way (engaging Compare still deselects ANY mask, including
        // this kind) — making that kind-aware too, so a `.luminanceRange`
        // mask could stay selected THROUGH engaging Compare, would be a
        // real further improvement, deliberately deferred (logged in
        // PROGRESS.md, not fixed this slice).
        if compareMode == .split, let fitRect = currentFitRect {
            CompareDividerOverlay(fitRect: fitRect, orientation: splitOrientation, position: $splitPosition)
        }
        // Click-drag-to-pan, once zoomed past fit. Not shown in Split —
        // the divider above already owns click-drag there; scroll-to-zoom
        // still works in Split (the `NSEvent` monitor doesn't depend on
        // this overlay), you just can't ALSO drag to reposition without
        // changing zoom. In Side by Side, TWO overlays (one per half, both
        // bound to the same `$zoomScale`/`$panOffset`) so dragging either
        // photo pans both in sync. D8's keyboard pan (`handleImagePaneKeyPress`
        // below) reuses the same `canZoom && zoomScale > 1 && compareMode
        // != .split` gate. While the Remove tool is active this layer is mounted only with Space held
        // (`RetouchZoomRules.mountsPanLayer`), whereas the arrow keys always pan.
        if canZoom, zoomScale > 1, !isCroppingActive {
            if compareMode == .sideBySide, let (leftRect, rightRect) = sideBySideFitRects {
                PanOverlay(fitRect: leftRect, zoomScale: $zoomScale, panOffset: $panOffset)
                PanOverlay(fitRect: rightRect, zoomScale: $zoomScale, panOffset: $panOffset)
            } else if RetouchZoomRules.mountsPanLayer(canZoom: canZoom, zoomScale: zoomScale, compareIsSplit: compareMode == .split,
                                                      toolActive: retouchToolActive, spaceHeld: isSpaceHeld),
                      let fitRect = currentFitRect {
                // While the Remove tool is active this layer exists only with Space held (it would steal placement and handle drags),
                // and then grabs drags anywhere over the pane, not just over the fit rect.
                PanOverlay(fitRect: fitRect, grabRect: retouchToolActive ? CGRect(origin: .zero, size: containerSize) : nil,
                           zoomScale: $zoomScale, panOffset: $panOffset)
            }
        }
    }

    /// The Adjust sliders, or ONE of the point tools (Retouch / Red-Eye / Masks): one view serves all four, so the arming callbacks
    /// are wired once.
    private func adjustTabView(scope: AdjustTabView.Scope) -> AdjustTabView {
        let tab: EditorTab
        switch scope {
        case .adjust: tab = .adjust
        case .retouch: tab = .retouch
        case .redEye: tab = .redEye
        case .masks: tab = .masks
        }
        return AdjustTabView(
            document: document,
            panel: $adjustPanel,
            interactionMode: $interactionMode,
            // The Remove tool keeps the current zoom/pan (spots are placed zoomed in); it only leaves Compare and takes focus.
            // `spotID` is set only when a spot was picked from the SIDEBAR: while zoomed in it may be off screen, so it is panned
            // into view. (Selecting on the photo never moves the view: the user is working right there.)
            onEnterRetouchEditing: { spotID in
                compareMode = .off
                isImagePaneFocused = true
                revealRetouchSpot(spotID)
            },
            onEnterPointPickingMode: {
                compareMode = .off
                zoomScale = 1
                panOffset = .zero
                // Reviewer-caught: WB/Red-Eye arming is a bool
                // TOGGLE, so `.onChange(of: isPickingWhiteBalance/
                // isPlacingRedEyeCorrections)` always fires on a
                // true rising edge and grabs focus there. Mask
                // selection is by ID, not a toggle — clicking an
                // ALREADY-selected mask's row calls `select(_:)`
                // (which calls this closure) without changing
                // `selectedMaskID`, so the corresponding
                // `.onChange(of: adjustPanel.selectedMaskID)`
                // would silently NOT fire, leaving Escape
                // unreachable if focus had since moved to a
                // sidebar slider. Grabbing focus here too closes
                // that gap unconditionally — redundant but
                // harmless for WB/Red-Eye's own already-working case.
                isImagePaneFocused = true
            },
            scope: scope,
            isTabCurrent: { selectedTab == tab }
        )
    }

    private var editControls: some View {
        // The histogram + EXIF header is pinned ABOVE the scroll (Edit tab only); `.tabScrollMemory` stays on the ScrollView itself.
        VStack(spacing: 0) {
            if EditorHistogramHeader.isShown(on: selectedTab) {
                EditorHistogramHeader(
                    data: document.histogramData,
                    mode: $adjustPanel.histogramDisplayMode,
                    cameraInfo: document.cameraInfo)
                Divider()
            }
            editScroll
        }
        .disabled(document.currentImage == nil || document.isSwitchingToOriginal)
        .background(Theme.panel)
    }

    private var editScroll: some View {
        ScrollView {
            Group {
                switch selectedTab {
                case .adjust: adjustTabView(scope: .adjust)
                case .retouch: adjustTabView(scope: .retouch)
                case .redEye: adjustTabView(scope: .redEye)
                case .masks: adjustTabView(scope: .masks)
                case .crop:
                    CropTabView(
                        document: document,
                        selectedAspect: selectedAspect,
                        onSelectAspect: { selectAspect($0) },
                        onReset: { resetCropTab() },
                        autoCropAspectRatio: { effectiveAspectRatio },
                        rotateEnabled: RotateAvailability.isEnabled(
                            hasImage: document.currentImage != nil, loadInFlight: document.isLoadInFlight,
                            renameWorking: renameModel.isWorking, cullActive: false, showLibrary: false),
                        toolSections: $adjustPanel.toolSections
                    )
                case .looks:
                    LooksTabView(document: document, catalog: catalog, previews: lookPreviews, panel: $adjustPanel)
                }
            }
            .padding(.horizontal)
            .padding(.bottom)
            // Both `HSplitView` panes start at the SAME native y-offset below the window's toolbar chrome; a small fixed top
            // clearance (there is no tab bar above the photo any more, so nothing needs measuring to line the two up).
            .padding(.top, Theme.Space.m)
            .editSliderResets(document)
            // Belt-and-suspenders: guarantees this content block always
            // fills the full width the ScrollView offers.
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // The REAL bug (confirmed live, not guessed): this ScrollView was
        // starting scrolled a row past the top on appear — "Temperature"
        // existed and was correctly laid out, just not visible until
        // scrolled up manually. Not a padding/spacing problem at all (the
        // top padding above is a separate visual-alignment choice, not THIS bug's fix).
        // `.defaultScrollAnchor(.top)` pins the initial/default scroll
        // position to the top explicitly, overriding whatever implicit
        // macOS focus-driven auto-scroll was otherwise moving it.
        .defaultScrollAnchor(.top)
        // The scroll bar is shown (B2, user decision 2026-11-17; it had been
        // hidden since 2026-09-03, when a THINNER bar was asked for). This
        // ScrollView wraps every Editor tab. `.scrollIndicators` is a pure
        // visibility switch; never reach into `NSScrollView` / `NSScroller`
        // here: an earlier fix that did broke all slider dragging (see the
        // "Sidebar content-shift-on-scroll bug" in docs/PROGRESS_HISTORY.md).
        // Showing or hiding the bar does not affect that bug (hiding was one
        // of the five things tried against it); that bug is still open. The
        // system "Show scroll bars" setting still decides overlay vs always.
        .scrollIndicators(.visible)
        .tabScrollMemory(tab: selectedTab, memory: $tabMemory)
    }

}

#Preview {
    ContentView(
        document: ImageDocumentModel(), catalog: CatalogModel(), pasteModel: PasteSettingsModel(),
        renameModel: RenameModel(), cull: CullModel(), bridge: EditorViewBridge(), showLibrary: .constant(false)
    )
    .environmentObject(ToastCenter())
}

extension ToolbarContent {
    /// Drops the circular / capsule background the macOS 26+ toolbar draws behind each item, leaving just the icon (a flatter,
    /// more minimal look). A no-op before macOS 26, where that background does not exist, and ALSO while `UIDesignRequiresCompatibility`
    /// is set in the Info.plist (compatibility mode draws no such background): today the flat toolbar comes from that key, and this is the
    /// fallback if the key is ever removed or ignored.
    @ToolbarContentBuilder
    func withoutToolbarBackground() -> some ToolbarContent {
        if #available(macOS 26.0, *) {
            self.sharedBackgroundVisibility(.hidden)
        } else {
            self
        }
    }
}

// MARK: - Feedback area

/// Where toasts and the activity strip sit: the bounds of the marked view (`feedbackArea()`), so they float over the photo or the grid
/// rather than the whole window. The first marked view wins; with none marked the host falls back to the whole window.
struct FeedbackAreaKey: PreferenceKey {
    // Computed (not a stored static) so Swift 6 strict concurrency accepts a non-Sendable `Anchor`.
    static var defaultValue: Anchor<CGRect>? { nil }

    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

extension View {
    /// Marks this view as the area toasts and the activity strip are centred in.
    func feedbackArea() -> some View {
        anchorPreference(key: FeedbackAreaKey.self, value: .bounds) { $0 }
    }
}

// MARK: - Feedback host

/// The bottom overlay (the toast above the activity strip) and the two things that pause the toast clock: a sheet being up and the app being
/// inactive. Kept as its own small modifier because `ContentView.body` is close to the type-checker's limit, and so that ONLY this modifier
/// observes the `ToastCenter`: `ContentView` itself must not, or its whole body would run again on every hover and every app switch.
struct FeedbackHostModifier: ViewModifier {
    @EnvironmentObject private var toasts: ToastCenter
    let sheetPresented: Bool
    let activities: [ActivityItem]
    /// The five Library tools' rows; observed here and nowhere else (not by `ContentView`).
    @ObservedObject var tools: ActivityCenter
    let onCancel: (ActivityItem.Kind) -> Void

    func body(content: Content) -> some View {
        content
            .overlayPreferenceValue(FeedbackAreaKey.self) { anchor in
                GeometryReader { proxy in
                    // No marked view reports an area (Cull): the whole window, as before.
                    let area = anchor.map { proxy[$0] } ?? CGRect(origin: .zero, size: proxy.size)
                    FeedbackOverlay(toasts: toasts, activities: ActivityItem.ordered(activities + tools.items), onCancel: onCancel)
                        .frame(width: area.width, height: area.height, alignment: .bottom)
                        .offset(x: area.minX, y: area.minY)
                }
            }
            .onChange(of: sheetPresented, initial: true) { _, presented in toasts.setSheetPresented(presented) }
            // The notifications below only report CHANGES: a window that appears while the app is in the background starts paused.
            .onAppear { toasts.setAppActive(NSApp.isActive) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in toasts.setAppActive(false) }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in toasts.setAppActive(true) }
    }
}

/// The four import entries shared by the toolbar's Add Photos menu and the File menu's Import submenu, so each action has one definition.
/// Each caller passes its own disabled state (the menu adds `cull.isActive ||`: the toolbar is hidden in Cull, the menu is not; the Copy
/// Photos gate differs between the two on purpose and is kept as it was).
struct ImportMenuItems: View {
    let catalog: CatalogModel
    let document: ImageDocumentModel
    let renameModel: RenameModel
    @Binding var showLibrary: Bool
    let openDisabled: Bool
    let importDisabled: Bool
    let copyPhotosDisabled: Bool

    var body: some View {
        Button("Open…") {
            guard !renameModel.isWorking else { return }
            // Switch to the Editor BEFORE the load, so a RAW photo's loading indicator is visible (same order as a grid tap).
            guard let url = document.chooseImageURL() else { return }
            showLibrary = false
            Task { await document.load(from: url) }
        }
        .disabled(openDisabled)
        Button("Import Folder…") {
            catalog.importFolder()
        }
        .disabled(importDisabled)
        Button("Import Folder Tree…") {
            catalog.importFolderTree()
        }
        .disabled(importDisabled)
        Button("Copy Photos into Library…") {
            catalog.importCopyRequested = true
        }
        .disabled(copyPhotosDisabled)
    }
}

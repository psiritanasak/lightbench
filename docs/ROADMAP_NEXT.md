# Roadmap after Phase 8 (written 2026-12-09)

Phases 1-8, the 14 UI-redesign slices and the info panel are DONE (CLAUDE.md). This file orders what is left. Effort sizes are rough
guesses (S = under half a day, M = about a day, L = several days), not measurements. Rule as before: ONE feature per session, a plan first,
the Opus `reviewer` on every diff, the full suite before a merge, nothing pushed or released unless the user asks.
Sources: IMPROVEMENTS.md ("At a glance", D35, D109-D113) and PROGRESS.md.

## Phase 9 - Ship what is on master (next)
Master is ahead of v1.5.0 by AVIF, WebP, focus stacking, tethering and the sheet fixes. Nothing here needs new code.
1. **Release 1.6.0 notes** `docs/RELEASE_NOTES_1.6.0.md` (S): AVIF; WebP and its new libwebp dependency (BSD-3 + PATENTS, ThirdPartyNotices.md);
   focus stacking; tethering with camera mode clearly marked UNVERIFIED; the sheet fits. Model: 1.5.0's notes (arm64 only, unsigned).
2. **Release preflight** (S): `scripts/release.sh --check`; a clean-machine style launch of the built app (the WebP SPM package is the
   first C target: confirm Release build, signing and the sandbox are unaffected).
3. **Decisions for the user:** a universal (arm64 + x86_64) build or arm64 only; whether to keep the guessed `com.apple.security.device.usb`
   entitlement in the release or hide camera mode until it is tried on a camera.
Exit: a built, installed 1.6.0 zip the user approved. Publishing (tag, GitHub release) only when asked.

## Phase 10 - Verification debt (needs the user, a camera or real photos)
Each item either passes (then it is recorded) or produces a bug to fix in Phase 11.
1. **Camera tethering on a real camera** (M, the riskiest unknown): does the browser see the camera in the sandbox with and without the USB
   entitlement; does `didAdd` fire for a shutter capture; Stop mid-download; RAW + JPG pairs.
2. **Focus stacking on a real 3-12 frame sweep** (M): Auto-align success, ghosting, time and memory at 24 MP (the only 24 MP x 12 run was an
   upper bound under load with GPU memory not measured). Tune the by-eye constants only after seeing real frames.
3. **WebP in other apps** (S): a browser, Preview, a messaging app; sRGB / Display P3 / Adobe RGB; keywords in XMP.
4. **The older hand-check list** (S each): relaunch with a PHYSICAL drive unplugged, a real NAS, Detect Dust on real photos, trackpad pinch,
   a real Finder drag, real faces, the blocked-photo chip and dialogs, Undo / Redo / Revert greying, populated People / Recently Deleted
   lists, a window at the 412 pt minimum (only Export fits there).

## Phase 11 - Hardening (small, can be done in any spare session; each S)
**STATUS 2026-12-11: CLOSED. Items 1, 2 (except batching, deliberately not built, see D113), 3, 4 (fit at 412 pt computed, NOT yet checked on screen) and 5 (except the D102 token renaming, skipped on purpose) are DONE and merged; item 6 (bugs from Phase 10) waits for Phase 10.**
1. Focus stack: a pure helper for the chained homographies + a test that reaches the `isPlausible` refusal; a separate "frames drifted too far
   apart" message instead of 'not enough matching detail' (D112).
2. Tether: `{seq}` persists across sessions (today it restarts at 1, giving " (2)" names); RAW+JPG pairs keep one name when only one
   collides; a failed folder-mode file is offered again but dropped by `seen`; batch the per-arrival catalog refresh (D113).
3. Export: `writeLimited` render failure says 'file size limit' (D111); WebP faster mode / lossless option are optional.
4. Sheets: make the 412 pt minimum window fit for Duplicates / People / Recently Deleted (shrink further or scroll the whole sheet).
5. Older nits already logged: draft-then-Rename click (D100), `SheetStatus.classifying` heuristic (D101), `px` token names (D102),
   watched-folder nits (D108), the unused `stopWatchedFolders()`.
6. Any bug found in Phase 10.

## Phase 12 - Library robustness (M-L each, each its own plan)
Ordered by how much a user can lose without them.
1. **Relocate a whole missing folder** (M): today only single files can be relocated (D5); one folder move should repair every photo under it.
   **STATUS 2026-12-11: built and merged (batches 1+2, D115); the on-screen live check (batch 3) is still owed.**
2. **Catalog corruption detection / repair** (M): the backup system exists (D66); add an integrity check on open and a guided repair.
3. **Background Activity Manager** (M): one place to pause / resume face, duplicate and metadata scans and Smart Preview builds.
4. **Assisted Culling** (L): eye-open / focus scoring to suggest rejects (Vision-based, on-device; needs a spike on real photos before any promise).

## Phase 13 - Editor capability (L each; plan + spike first)
1. **HDR editing / output** (L): the pipeline already keeps linear values above 1.0; needs an EDR display path, an HDR headroom control and
   an export colour-space story. Spike first (what the display and ImageIO can do on macOS 14).
2. **Zoom-while-cropping** (S-M): Z key in the Crop tab.
3. **Chained / better focus-stack alignment and exposure matching** (M): only if Phase 10 shows real stacks failing.

## Blocked or declined (do not start without a new decision)
- **Signed + notarized release:** needs an Apple Developer account.
- **DNG and JPEG XL export:** ImageIO cannot write them; a hand-written DNG read back with wrong colours; libjxl needs C++ / CMake (D111).
- **Sky / Object masks:** need a model (declined 2026-10-05). **Generative remove / expand:** needs inpainting.
- **Lens distortion and automatic chromatic aberration:** no lens-profile data. **Print / Map / Slideshow:** low value.
- **An agent / MCP control surface:** lowest priority.

## Suggested order
Phase 9 now (it unblocks a release) -> Phase 10 as soon as a camera and real photos are at hand (it decides what Phase 11 contains) ->
Phase 11 items between larger work -> Phase 12 (1, 2, 3) -> Phase 13 (done in part: zoom-while-cropping, HDR export, HDR preview built; gain-map export remains). Assisted Culling and HDR are the two
biggest bets; spike both before committing to either.

## Phase 13 planning notes (2026-12-14, read-only planner; API claims marked unverified come from memory, the spikes settle them)
**Zoom-while-cropping (small, do first):** crop mode resets zoom (`EditorTab.keepsCompareAndZoom` is false only for `.crop`) and `canZoom` is false while `isCroppingActive` (ContentView ~222-260). `CropOverlayView` takes only `fitRect` and derives all geometry from it, drags divide by its size: passing `ZoomPanGeometry.displayedRect(fitRect:zoom:pan:)` is mostly a one-argument change; precedent `RetouchSpotsOverlay` + `RetouchZoomRules`. Slices: (1) pure `CropZoomRules` + tests (insets <-> rect at zoom 1/2/4 with pan, clamp 0.45, a drag at zoom 2 gives half the inset delta), (2) wiring (`keepsCompareAndZoom`, drop `!isCroppingActive` from `canZoom`, pan layer only with Space or zoom>1 outside the crop rect, overlay hit areas clipped to the pane), (3) bare key `z` via `AppKeyCommand` + a `KeyboardShortcutCatalog` row (both-direction pins), (4) live check. Effort 1-1.5 days. Risks: scroll-zoom vs handle drags, rotated quarter turns, handles off-screen when zoomed.
**HDR editing/output (spike first):** today the Metal view is `.rgba16Float` with an sRGB-tagged layer, EDR never opted in (`wantsExtendedDynamicRangeContent`/`edrMetadata` unused), the final `ciContext.render(... colorSpace: sRGB)` does NOT clamp: a 3.0 value reaches the half-float drawable (D116 S2; what was missing is the layer's EDR flag and colour space, built as D121); histogram/thumbnails are SDR 8-bit by design. Spikes (headless): (1) screen headroom probe, (2) render-through probe (a 3.0 input survives an extendedLinearDisplayP3 render), (3) HEIC10 PQ export probe (`heif10Representation`), (4) gain-map probe (macOS 14 vs 15 availability), (5) SDR-vs-EDR zero-regression readback. Build order: slice 1 pure `HDRHeadroomMath` + probes; slice 2 HDR EXPORT first (HEIC10 PQ/HLG, half-float TIFF; an Export 'Dynamic range' row; headless-verifiable); slice 3 opt-in on-screen 'HDR preview' (needs an HDR display to verify; keep SDR path untouched); slice 4 optional Adaptive HDR gain map. Recommendation: spike, then export first; do not build the slider UI before the spikes.
**Order:** zoom-while-cropping first, HDR spikes in parallel, then HDR export.

**STATUS 2026-12-14:** zoom-while-cropping BUILT, MERGED and live-checked (core paths; D117). HDR: five probes merged (D116); HDR export (10-bit PQ/HLG HEIC + an Export 'Dynamic range' row) is the next recommended slice, awaiting a go-ahead.

**STATUS 2026-12-14 (later):** HDR EXPORT built and merged (D118; live check + an HDR display still owed). Remaining Phase 13: on-screen HDR preview (needs a human at the built-in display), gain-map JPEG/HEIC (macOS 15+). Phase 12 still has catalog repair, a background scan manager and assisted culling.

**STATUS 2026-12-15 (later):** Phase 12 item 2 (catalog corruption detection + repair) BUILT and merged (D119; live check owed). Scan manager: plan done, build a small v1 when chosen (popover, Low Power Mode policy, Smart Previews real pause). Phase 9: release prep merged (universal release.sh, 1.6.0 notes draft); release NOT started.

**STATUS 2026-12-17:** Phase 12 items 2 (catalog repair, D119) and 3 (Background Tasks v1, D120) BUILT and merged; live checks owed for both. Remaining Phase 12: assisted culling. Open product question: a launch catch-up for held Smart Previews. Phase 9 release 1.6.0 prepared, not started.

**STATUS 2026-12-18:** opt-in on-screen HDR preview BUILT in a worktree (D121; a human check at an HDR display is owed). Remaining Phase 13: gain-map JPEG/HEIC (macOS 15+).

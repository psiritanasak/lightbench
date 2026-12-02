# Smart Previews (offline editing): batches 1, 2 and 4

Status: engine and pure layers (batches 1, 2, 4) plus the Editor integration (batch 3, last section). Build triggers, Preferences,
badges and the launch / mount flusher (batch 5) are not here. Live in the app: the three engine gates (Export, Enhance, Merge) and,
once `document.smartPreviews` is set (ContentView does it when the catalog opens), the Editor path.

## Decisions this follows (user, 2026-12-01)

- Offline edits wait in a spool in Application Support until the volume returns.
- A sidecar that changed meanwhile is a CONFLICT the user resolves; never auto-merged, never overwritten.
- Cache: HEIC, 2560 px long edge, quality 0.85, Display P3, `Application Support/PhotoApp/SmartPreviews/<aa>/<hash>.heic`.
  A larger "high quality" size exists only as `SmartPreviewQuality.highQuality` (3840, not built by anything).
- RAW previews are built at identity RAW-native settings through `RawDecoder` + `RenderGate`, then downscaled by `ProxyBuilder`.
- Build-on-import is opt-in, off by default (a later batch).
- Export of an offline photo refuses and never exports a preview. Virtual copies share one preview per master file.

## What was built

Catalog (`Sources/Catalog`)
- `Migrations/021_smart_previews.swift`: `smart_preview` (photoId PK, cascade with the photo; plus an `orientationBaked` flag) and
  `pending_edit` (editKey PK, `photoId` with NO foreign key on purpose, `payloadFile`, `baseSidecarFingerprint`, `status`,
  `statusDetail`). The edit JSON is a spool FILE, not a column, because it can carry the whole `_history`.
- `SmartPreviewRecord`: the row, `cacheKey` (SHA-256 of path | size | mtime ms | formatVersion | decoderVersion; never of file
  bytes), `ownerID(of:)` (a virtual copy resolves to its master), `SmartPreviewQuality`. `CatalogDatabase+SmartPreviews`: CRUD.
- `OriginalAvailability` + `OriginalAvailabilityProbe` (injected) + `FileSystemOriginalAvailabilityProbe` (background queue,
  dedicated threads, a `Task.sleep` timeout of 2 s by eye, at most 4 blocking probes per volume root: a hung mount pins up to 4
  threads until the OS call returns, and further calls for that volume answer `.timedOut` at once, so the caller never waits) +
  `OriginalOfflineError`.
- `EditorSource.resolve(photo:preview:previewFileIntact:availability:)` -> `.original` / `.smartPreview` / `.unavailable(message)`.
- `PendingEdit`, `PendingEditStatus` (queued, needsReconnect, conflict, failed), `PendingEditFingerprint`
  (whole-sidecar SHA-256; "none" = no sidecar), `CatalogDatabase+PendingEdits`.
- `PendingEditReconcile`: the pure state machine (`decide(Facts) -> Decision`).

Rendering (`Sources/Rendering`)
- `SmartPreviewStore`: paths, atomic write, `isIntact` (size check), garbage collection against a referenced-key set, delete all,
  bytes used. Key validated as 64 lowercase hex before it becomes a path component.
- `SmartPreviewBuilder`: stat -> `SourceIntegrity` (a truncated file is refused) -> `RawDecoder.decode` at `.identity` (EXIF
  orientation baked) -> `ProxyBuilder.build` -> HEIC Display P3 8-bit -> store. Records decoder version (RAW: Core Image decoder
  version; else "imageio"). Reports `overRangeFraction` (pixels with a channel above 1.0 in the working space before encoding).
  Writes only inside the store folder.
- `PendingEditStore`: spool payload + row. First enqueue records the base fingerprint; later enqueues keep it.
  `SidecarStore.encodedData` was lifted out of `write(_:historyObject:...)` (behaviour-preserving) so the spool holds byte-identical JSON.
- `PendingEditFlusher` (actor with its own gate, because an actor does not serialise across `await`: a first draft let two
  concurrent passes both write, caught by a test): `reconcile`, `reconcileAll`, `resolve(.keepOffline / .keepDisk)`.
- `OriginalAvailabilityGuard` (batch 4) and its calls in `PhotoExporter.exportReporting` / `exportOriginal`, `PhotoEnhancer.enhance`,
  `PhotoMerger.mergeHDR`, `PanoramaMerger.mergePanorama`, each BEFORE the `SourceIntegrity` check (source-pinned by a test).

UI layer, one small file: `Sources/UI/SidecarPendingEditAccess.swift`, a `PendingEditFolderAccess` that only resolves an existing
bookmark (never `resolveOrRequest`, never a panel).

## Reconcile rules (what the tests pin)

Order: damaged payload -> failed; original offline -> wait (no folder scope is opened); no folder grant -> needsReconnect; disk
file already equals the payload -> alreadyApplied (row removed, no second write); disk unreadable -> conflict; disk absent ->
write if base was "none" or unknown, else conflict (diskRemoved); disk present -> write only if its fingerprint equals the base,
else conflict (diskChanged); base unknown + a file exists -> conflict (baseUnknown). `keepOffline` copies the disk file into
`PendingEdits/Conflicts/` first, then writes; it still needs the original and a folder grant. `keepDisk` deletes the spool entry.
A write is read back and compared byte for byte before the row is removed.

## Seams for later batches

Batch 3 (Editor integration)
- Resolve the source: probe (`FileSystemOriginalAvailabilityProbe`, off-main), fetch `smartPreview(forOwnerID:)`, call
  `EditorSource.resolve`. A `.smartPreview` load decodes the HEIC (already upright, `orientationBaked`) instead of `RawDecoder`.
- While on a preview: every edit goes to `PendingEditStore.enqueue`, NOT to `saveSidecarNow`. The base fingerprint is
  `PendingEditFingerprint` of the sidecar bytes the model LOADED (`PendingEditFlusher.readDisk(...).fingerprint` or the bytes the
  load already read), "none" when the load found no file, nil when the model did not load it. This is the D81 proof of ownership.
- RAW photos: the preview must not run the RAW-native controls (Exposure EV, RAW white balance, RAW NR / sharpness / detail /
  moire) as real decoder settings; they are meaningless on an 8-bit HEIC. Disable or hide them, but keep their values in the state
  so they apply on reconnect. `rawDecoderVersionPin` must not be captured from a preview load.
- When the original returns while a photo is open, ask the user (or reload) rather than swap pixels under the edit.
- `PendingEditFlusher` is not owned by anything yet: the app should create one (`PendingEditStore.defaultDirectory()` +
  `SidecarPendingEditAccess(isCatalogFolderActive: { catalog.activeFolders.contains($0.path) })`) and call `reconcileAll()` at launch
  and on `NSWorkspace.didMountNotification`.
- Preview-vs-original pixel dimensions differ: any geometry stored as fractions is fine; anything in pixels (spot sizes, brush
  radii if stored absolute) needs a check.

Batch 5 (UI and build triggers)
- Build triggers: per selection, per collection, opt-in on import (`AppPreferences` switch, default off); the cache size readout
  (`SmartPreviewStore.bytesUsed()`), "delete all" (`deleteAll()` + `deleteAllSmartPreviews()`), garbage collection after photo
  removal and rebuild (`garbageCollect(referencedKeys:)` with `referencedSmartPreviewKeys()`).
- A staleness check: `SmartPreviewRecord.matchesOriginal(fileSize:mtime:)` when the original is reachable; rebuild when false.
- Offline badge and the conflict prompt (keepOffline / keepDisk), the needs-reconnect message and a "Reconnect folder" action
  (the only place a panel may open).
- Export: batch skips already surface as failures with the first message through `ExportModel` (an alert, correct per the "not
  written is an alert" rule). A separate "skipped (offline)" count would need `ExportModel`/`ExportSummary` changes (UI).
- Export command enablement: NOT done. A model rule in `PhotoActionMenu` would need an "offline targets" fact in
  `PhotoActionContext` that nothing produces yet; add the field and its single producer together, in the model, not per surface.
- `AlertSitesTests` and the sheet lists: any new alert or sheet must be classified there.

Batch 6 (not started): high-quality option, preference wiring, catalog backup interplay (a backup holds neither previews nor the
spool; the spool is real user data, consider including a note in the backup sheet), Trash/Rename/Relocate interplay (a renamed or
relocated photo changes its edit key and cache key: the spool row's `editKey` would then not match).

## Measured here (this session, these tests)

- A 4000x3000 JPEG builds to 2560x1920 HEIC; a 4000x2000 JPEG with orientation 6 builds to 1280x2560 with no orientation tag;
  an 800x600 JPEG stays 800x600; a 3200x2000 HEIC source builds to 2560x1600 (SmartPreviewBuilderTests).
- A synthetic extended-range image (value 3.0 over half the frame) reports `overRangeFraction` 0.5 within 0.02 and its HEIC reads
  back without the headroom (the over-range half decodes at >= 250/255 while the 0.5 half stays under 200/255).
- Not measured: HEIC file size per megapixel, build time per photo, any RAW build (no RAW fixture exists in `Tests`; the RAW path
  is exercised only by the shared `RawDecoder` tests, so a real NEF build is UNVERIFIED), memory during a batch build.

## By-eye conventions to revisit

2560 px and quality 0.85 (user's numbers, not tested against edit quality), the 2 s availability timeout, the probe refusing only
`.volumeOffline` and `.timedOut` (a missing file on a mounted volume keeps its old `unreadableSource` refusal), one preview per
master, 8-bit HEIC.

## Risks

- Spool divergence: the spooled JSON is the whole state, not a delta, and the base fingerprint is taken once. If the user edits the
  same photo on another machine, the result is a conflict by design; there is no merge. A user who ignores a conflict leaves two
  versions; the spool entry stays until resolved.
- Resolution-dependent effects: Clarity, Texture, Dehaze, Sharpen, Grain, Defringe and Glow use radii that are fractions of the
  image size, so they look close but not identical at 2560 px (the batch 3 audit measured how close). Noise Reduction is different:
  it has NO extent term at all (`kNoiseReductionSpan`, D18), so it is the stage most likely to look different; sharpening judgement
  on a preview is unreliable.
  The preview is also cropped/oriented identically only for edits stored as fractions.
- RAW mismatch: the preview is a default-settings render at the build-time decoder version. RAW-native edits (exposure EV, WB
  eyedropper, NR) cannot be previewed faithfully; the original, once back, renders differently from what the user saw.
- HEIC 8-bit, no headroom: highlights above 1.0 (RAW headroom, wide-gamut saturation) are clipped in the preview, so Highlights /
  Whites / Exposure-down edits look different offline than on the original. 10-bit was not tried.
- A photo whose catalog path is renamed or relocated gets a new cache key and edit key: its preview must be rebuilt and a spool
  row for the old key would be orphaned.
- Dead-mount probing: up to 4 dedicated threads per dead volume stay blocked while the OS call hangs (bounded, not zero).
- `SidecarPendingEditAccess` resolves with `forgetOnFailure: false`; the interactive `resolvedURL(for:)` still self-heals.
- Spool payload files are named by content (`<sha(editKey)>-<sha(payload)>.json`) and a pass removes only the payload it read
  (`PendingEditStore.completeFlush`); a newer edit arriving mid-flush stays queued with its base moved to what was just written.
  `resolve(... shownPayloadFile:)` takes the `PendingEdit.payloadFile` the user was shown; a newer payload gives `.superseded`.
- `EditorSource` offers a preview only for `.volumeOffline` / `.timedOut`.

## Second review round: changes and known gaps

Changed
- `PendingEditStore.cleanOrphans()` removes unreferenced, validly named payload files older than 10 minutes (by eye) at the top of
  the spool folder; `Conflicts/` and foreign names are never touched. Nothing calls it yet (call it at launch, batch 3).
- One `AsyncMutex` per spool directory (static registry by resolved path), and `enqueue` reads the existing row and saves in one
  database transaction.
- A first `.timedOut` is retried once with a longer timeout (`OriginalAvailabilityGuard.retryTimeout`, 10 s by eye) before an
  engine refuses or `EditorSource`'s caller treats the drive as offline (`OriginalAvailabilityGuard.resolve`). Saturation
  (`perVolumeLimit` stuck probes) answers `.timedOut` at once, and only occurs after earlier probes were already stuck.
- Export > Original goes through `PhotoExporter.exportOriginalGuarded` (async, bounded probe and retry). The synchronous
  `exportOriginal` no longer probes at all; a test pins that `ExportModel` does not call it directly.

Known gaps, not fixed
- A leftover mount-point folder after an unclean unmount reads as `.fileMissing`, not offline (so no preview is offered and the
  engines' old `unreadableSource` refusal applies). Checking for a real mount point (device id differs from `/Volumes`) was not
  implemented.
- An edit arriving in the middle of a pass can briefly show a wrong "missing or damaged" status on its row; the next pass recovers.
- `keepOffline` does not re-check that the disk sidecar still matches the version the user was shown; the verified backup in
  `PendingEdits/Conflicts/` makes it recoverable.
- `AsyncMutex` waiters are not cancellable: a cancelled task still waits its turn.

## Batch 3: Editor integration (built; NOT checked on screen)

Built (in `ImageDocumentModel`, `Sources/UI`, `Sources/EditEngine`; no CatalogModel / Preferences / grid / PhotoActionMenu / PhotoAppApp changes)
- `EditorSourceKind` (`.original` / `.smartPreview`) and `ImageDocumentModel.sourceKind` (published). `load(photo:)` asks
  `SmartPreviewEnvironment.resolve(photo:)` BEFORE any decode: `OriginalAvailabilityGuard.resolve` (retry rule) off-main, then, only when
  the original is unreachable, the catalog preview row + `SmartPreviewStore.isIntact`, then `EditorSource.resolve`. `.original` takes the
  old path, `.smartPreview` loads the HEIC (plain `CIImage`; an `orientationBaked` preview is not rotated again, an unbaked one gets the
  file's own orientation through `RawDecoder.exifOrientation`), `.unavailable` shows its message as the open error. The generation token
  is bumped before the probe so a newer load supersedes a waiting one. `load(from:)` (Open..., drops) never touches the feature.
- On a preview: no RAW materialize / version pin / `confirmedOrientation` (`currentRawOrientationIsUp` false, no decoder support), no
  sidecar read, no EXIF / depth file reads; `redecodeForRawNativeChange` and the RAW eyedropper fast path are off (`sourceKind ==
  .original` guards); `reloadCurrentPhotoFromSidecar` does nothing. RAW-native values stay in the edit state.
- Save routing: `saveSidecarNow` takes its snapshot as before, then, when `sourceKind == .smartPreview`, goes to
  `PendingEditStore.enqueue` through a serial task chain (`SidecarStore.encodedData` bytes, `_history` included) and returns BEFORE any
  folder access, D81 read or panel. D81 ownership is not used on a preview (nothing is read from or written to the sidecar). The base
  fingerprint is always nil: the sidecar is unreachable, so it is unknown. Consequence (reconcile rules): if the photo already has an edit
  file at reconnect the user gets the conflict choice; if it has none it is written without asking.
- Reopening a preview photo restores its spooled state and `_history` (`SidecarStore.historyArchive(fromData:)` was lifted out of
  `readHistory`). KNOWN GAP: edits saved earlier beside the (now offline) original are NOT visible on the preview, because the sidecar
  cannot be read; the preview opens at the spooled state or at untouched settings. Follow-up for the build step (batch 5/6): snapshot the
  sidecar bytes when the preview is built and use them as the offline baseline and as the base fingerprint.
- Chip: `SidecarSaveStatus.waitingForOriginal(edits:)` shows "N edits waiting for the original" with a "Check Again" action
  (`.checkOriginal`). N = undo steps since the preview opened (min 1), or the restored history position.
- `SmartPreviewFeatureGate` (pure, `Sources/EditEngine`): ONE table `rules` over `SmartPreviewFeature` (RAW-native controls and the RAW WB
  eyedropper: RAW photos only; retouch placement, Detect Dust, Subject / Depth masks, Protect skin, Auto Straighten / Upright / Auto
  Crop, Enhance, Export, Merge: always). `ImageDocumentModel.featureReason(_:)` is the one query. Wired to: the RAW section (disabled,
  reason above it, Reset RAW off), Pick White Balance, Place Spots / Add Spot / Detect Dust, the Subject and Depth tiles, Protect skin,
  the Auto buttons and Upright, the rail's Enhance. The model entry points (autoStraighten, autoCrop, autoUpright, detectDust,
  selectSubject, generateDepth, setProtectSkin) also refuse with the reason. Export / Merge are in the table for completeness; their
  engines already refuse and the Editor has no control for them.
- Hot swap: while a preview is open the model polls the injected probe (`pollInterval`, 5 s by eye; no `NSWorkspace` mount observer was
  added) and sets `originalAvailableToSwitch`. `SmartPreviewBanner` (above the rating bar) says "Editing a Smart Preview. The original is
  offline.", shows the resolution note and, only when the original answers, "Original available - Switch". Nothing swaps silently.
  `switchToOriginal()` flushes the pending edit into the spool, runs `flusher.reconcile`, and on `.flushed` / `.alreadyApplied` /
  `.noPending` reloads the original and puts the in-memory undo history back (when the state equals the history's end). `.conflict` opens
  `SmartPreviewConflictSheet` (SheetScaffold, medium, radio choice, NO default button, Apply enabled once chosen); `keepOffline` /
  `keepDisk` go through `flusher.resolve(shownPayloadFile:)`. Dismissing keeps the preview open and the spool untouched. Offline /
  needs-reconnect / failed outcomes post an error alert (the user asked for the switch and it did not happen) and stay on the preview.
  The sheet is counted in `AlertSitesTests` (11 sheets), listed in `ContentView.anySheetPresented` and in `SheetScaffoldTests.sheetFiles`.
- Export nit: `ExportModel` now calls `OriginalAvailabilityGuard.require` BEFORE `PhotoExporter.loadEditState` (source-pinned).

### Seams (for batch 5 or tests)
- `ImageDocumentModel.smartPreviews: SmartPreviewEnvironment?` (nil = feature off, every photo opens as before). `SmartPreviewEnvironment`
  (`Sources/UI/SmartPreviewEditing.swift`) holds `database`, `store`, `spool`, `flusher`, `probe`, `retryTimeout`, `pollInterval`.
  `SmartPreviewEnvironment.standard(database:flusher:isCatalogFolderActive:)` builds the real stores and, when no `flusher` is passed, a
  private `PendingEditFlusher` (non-prompting `SidecarPendingEditAccess`). ContentView's `SmartPreviewWiringModifier` fills the property
  in when the catalog database exists and ONLY if nothing set it first, so batch 5 can assign its own environment (with the launch
  flusher it owns); the model reads the property at each load / switch.
- The preview-record lookup is inside `SmartPreviewEnvironment.resolve` (database + store); no protocol was added. Replace it by
  passing another database / store in the struct.
- Tests inject a stub `OriginalAvailabilityProbe`, a stub `PendingEditFolderAccess` and a recording `SidecarFolderAccessing` (asserts no
  panel request on a preview session): `SmartPreviewEditingTests`.

### Pixel-scale audit (`SmartPreviewPixelScaleTests`)
The table below came from a temporary harness (a test that printed the numbers; it is NOT in the tree). The committed tests only pin
upper bounds with roughly 2x headroom over those numbers, so they catch a large regression, not a small drift.
Method: the pipeline on a half-size proxy (ProxyBuilder's clamp + Lanczos) vs the pipeline on the full image, halved; one 800 px
band-limited synthetic fixture, effect alone at a strong setting, 4 px border ignored. Stored geometry (retouch radius and source offset,
brush radius, mask shapes, crop) is in extent fractions (code reading + tests); the brush radius has a pixel floor.

    stage                  max abs   mean abs
    control (exp+contr)     0.03485   0.00027
    vignette                0.00168   0.00013
    glow (style)            0.01723   0.00012
    defringe                0.31317   0.00027
    texture                 0.08984   0.00066
    clarity                 0.10703   0.00063
    sharpness               0.10392   0.00227
    dehaze                  0.30273   0.00341
    noise reduction         0.12808   0.00392

Reading: vignette and glow follow the extent (within the control's own noise); texture, clarity and defringe are within about one
8-bit level on average; sharpness, dehaze and noise reduction diverge by about 2 to 4 levels on average (D18's mechanisms: quantised pixel
radii, a whole-frame statistic, no extent term). Maxima sit on hard edges (a 3 px fringe, a ring). Not measured: grain (a random field;
its cell size is a fraction of min extent with a 1 px floor), a real photo, a real scale of 0.2 to 0.45 (only 0.5 was measured; D18 shows
divergence grows at smaller scales), Calibration, Point Color. The Editor banner carries the one-line note.

### Review fixes (batch 3, second pass)
- A load waits for the spool write queued by the outgoing photo's flush (`offlineSaveTail`) before reading the spool.
- The banner always says "Edits saved with the original are not shown on this preview." (the baseline is never readable offline). The
  conflict sheet text is chosen by the reconcile reason (`OfflineConflictText`): for `.baseUnknown` it says the offline edits started
  from unedited settings, that Keep Offline REPLACES the earlier saved edits, and names `PendingEdits/Conflicts/` for the backup.
- `switchToOriginal` / `resolveOfflineConflict` capture the edit key and the Photo (carried in `OfflineEditConflict`), check
  `isStillOpenPreview` on entry and after every await, and never alert or reload for a different photo. After a successful flush the
  state must equal the flushed snapshot with nothing pending, else the flush runs again (3 tries); the next spool write is then based
  on the fingerprint of the file that pass wrote (`offlineBaseOverride`). Residual window: edits typed while the original is being
  reloaded (after the last check) are saved by the load's own flush into the spool, not the file.
- `load(photo:)`'s `.unavailable` branch clears `isLoadingImage` and re-runs the RAW re-decode if one was cancelled by the token bump.
- Retouch spot placement (`addRetouchSpot` both forms) refuses on a preview. Paste on a preview returns `.written` (never `.skipped` for
  a declined offline folder); the spool write is queued and serialised, and a later spool failure shows in the chip.
- The history survives a RAW switch: the only allowed difference after the reload is the backfilled `rawDecoderVersionPin`, which is
  applied to the kept history. NOT tested (no RAW fixture; the reload would need a real RAW decode).
- The chip no longer says "Nothing is lost if you quit": the spool write is asynchronous after the ~1 s debounce and there is no
  terminate flush (the original path has none either).
- The startup volume (`/`) is exempt from the per-volume probe saturation rule (`FileSystemOriginalAvailabilityProbe`), so concurrent
  probes can no longer answer `.timedOut` for a reachable internal-disk photo and open it from its preview. External and network
  volumes keep the limit (a test pins both).

### REQUIRED before release (not built): snapshot the sidecar at preview build time
Today a preview of a photo that already had saved edits opens WITHOUT them and spools with an unknown base, so every such photo ends in
a conflict at reconnect where Keep Offline replaces the earlier edits. Required fix: when a Smart Preview is built (the original and its
folder are reachable) store the sidecar bytes next to it (or in the `smart_preview` row), open the preview from that state, and use its
fingerprint as the spool's base. Until then the banner and the conflict text are the only protection.

### Not verified (needs the app)
- Everything on screen: banner layout, chip text, disabled tooltips, the conflict sheet, the Switch button, alert wording.
- A real unmounted external drive (tests stub the probe); the 5 s poll; the first-probe latency on every load (one off-main availability
  call, not timed). A hung network mount: a `.timedOut` retry can take 2 s + 10 s before a preview or an error is chosen.
- A real RAW preview opening (no RAW fixture: the RAW tests use a `.NEF` name over a JPEG preview).
- Sandbox: the flush needs a security-scoped grant for the photo's folder; `SidecarPendingEditAccess` only resolves existing bookmarks.
- Edge: if the flush succeeds but the original then fails to reload, the spool is already empty and the preview stays open; the next
  edit spools with an unknown base, which reads as a conflict against the file the flush just wrote.

### On-screen checklist
1. Unmount (or rename the folder of) a photo that has a Smart Preview; open it from the grid: the banner shows, Edit sliders work, the RAW
   section (RAW photo) and Auto / Upright / Spots / Subject / Depth / Dust / Protect skin / Enhance are greyed with a "needs the original" tooltip.
2. Move a slider: the chip says "1 edit waiting for the original"; quit and relaunch with the drive still off: the photo reopens with the edits.
3. A photo with NO Smart Preview and an offline drive: the open error says it has no preview.
4. A photo whose file is simply missing on a mounted drive: "Locate the file" message, no preview editing.
5. Reconnect the drive: within about 5 s "Original available - Switch" appears; nothing changes until clicked; click: the original opens,
   edits are kept, Undo still steps back, the `.photoapp.json` holds the edits, the chip clears.
6. Change the photo's `.photoapp.json` by hand (or on another machine) before switching: the conflict sheet opens, Apply is disabled until a
   choice is made, Esc leaves everything as it was; Keep Saved loads the disk edits; Keep Offline writes the offline edits and leaves a
   backup in `PendingEdits/Conflicts/`.
7. Deny the folder permission and switch: the alert says why, the preview stays, the edits stay queued.
8. Compare preview and original with Sharpening / Noise Reduction / Dehaze on: expect small differences, as the banner says.

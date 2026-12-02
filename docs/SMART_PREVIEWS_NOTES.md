# Smart Previews (offline editing): batches 1, 2, 4 and 5

Status: engine, pure layers, the Editor integration (batch 3) and (batch 5) the build triggers, queue, badges, filter, preferences
and the ONE offline-edit flusher, joined (see "Join" at the end).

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
  cannot be read; the preview opens at the spooled state or at untouched settings. SUPERSEDED: see "Sidecar snapshots" at the end (the
  preview now opens from a snapshot of the edit file kept while the original was reachable).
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
- (Superseded by "Sidecar snapshots": the banner shows "Edits saved with the original are not shown on this preview." only when no usable snapshot exists.) The
  conflict sheet text is chosen by the reconcile reason (`OfflineConflictText`): for `.baseUnknown` it says the offline edits started
  from unedited settings, that Keep Offline REPLACES the earlier saved edits, and names `PendingEdits/Conflicts/` for the backup.
- `switchToOriginal` / `resolveOfflineConflict` capture the edit key and the Photo (carried in `OfflineEditConflict`), check
  `isStillOpenPreview` on entry and after every await, and never alert or reload for a different photo. After a successful flush the
  state must equal the flushed snapshot with nothing pending, else the flush runs again (3 tries); the next spool write passes an
  explicit base (see "Spool base" below). Residual window: edits typed while the original is being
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

## Batch 5: build triggers, queue, badges, filter, preferences, flusher ownership

Built (all in `CatalogModel` + extensions, Rendering queue, Preferences, grid and filmstrip cells, menus)
- `Sources/Catalog/SmartPreviewPolicy.swift` (pure): `SmartPreviewSettings`, `SmartPreviewTarget` (one per owner: a copy shares its master's preview),
  `SmartPreviewBuildPlan.decide`, `SmartPreviewQueueState` (state machine), `SmartPreviewEviction`, `SmartPreviewSnapshot` + `SmartPreviewBadge`,
  `OfflineVolumeProbePlan`, `LibraryAvailabilityFilter`, `SmartPreviewGate`, `SpoolCleanupPolicy`, `OfflineEditsFeedback`, `SmartPreviewFeedback`.
- `Sources/Rendering/SmartPreviewQueue.swift`: ONE worker (`.utility`), pause / resume / cancel; cancel drops what has not started and never
  cancels the job in flight (a RAW render holds `RenderGate`). RAW builds still serialise through `RenderGate` inside `SmartPreviewBuilder`.
- `Sources/UI/CatalogModel+SmartPreviews.swift`: `SmartPreviewsCenter` (queue, store, probe, the ONE `PendingEditStore` + `PendingEditFlusher`),
  `startSmartPreviews(restoreReport:)` at launch (not under XCTest), `NSWorkspace` mount / unmount observers (1.5 s settle, by eye),
  `runOfflineEditsPass(manual:)` (single-flight, never prompts, `post`s results), `refreshSmartPreviewSnapshot()`, `buildSmartPreviews(for:automatic:)`,
  `discardSmartPreviews(for:)`, `enforceSmartPreviewCap`, `deleteAllSmartPreviews`, `smartPreviewsAfterImport(newerThan:)`.
- Triggers: Photo > Build Smart Previews / Discard Smart Previews (also in the cell menu, the ellipsis menu and the selection bar's More menu:
  they are `PhotoActionID.buildSmartPreviews` / `.discardSmartPreviews` in the ONE `PhotoActionMenu` model); build-on-import (Preference, OFF by
  default) after folder import, tree import, drop, Copy Photos and watched-folder registration; Library > Check for Offline Edits; Library > Pause /
  Resume Smart Previews; Cancel on the activity row (`ActivityItem.Kind.smartPreviews`, `ContentView`'s one `onCancel` line).
- Preferences > Smart Previews section: build on import, long edge 2048 / 2560 / 3200 (applies to NEW previews only; an existing preview is never
  rebuilt because the size changed: discard and build again), size cap (No limit, 1, 2, 5, 10, 20 GB; default 5 GB, by eye), disk used, Delete All
  (confirmation dialog). The "high quality" enum case is NOT exposed (nothing builds it).
- Badges: a small `SmartPreviewChip` overlay (grid cell bottom centre, filmstrip bottom leading, icon only there): Preview / Offline, and the
  pending-edit state (Edits waiting / Reconnect folder / Edit conflict / Edit not saved). Overlays only, never a resize. The parents read the
  snapshot and pass plain values to the cells (the cells' `catalog` is a non-observed `let`).
- Filter: "Any Availability / Has Smart Preview / Offline" in `LibraryFilterState` (counts in `menuFilterCount`), a full-row pop-up that appears only
  while a Smart Preview or an offline photo exists (or the filter is on; width 170: the real pop-up measured 162.0 pt offscreen, rounded up to the next 10), and a submenu in the collapsed Filters menu.
  `LibraryFilterBarLayout.fullRowWidth/mode` take `showsAvailability` (default false, so existing numbers are unchanged). Not saved in a smart
  collection (like sort); saving one clears it.

Availability probing: ONE bounded probe per mounted volume root (`/Volumes/<name>`; the startup volume is never probed), concurrent only across
distinct volumes, via `OriginalAvailabilityGuard.resolve` (the retry after a first timeout). A volume's answer applies to every photo on it.
A dead mount therefore costs one probe (<= 4 threads, the tracker's per-volume limit), not one per photo. Known consequence: a single photo
missing on a mounted volume is NOT "offline" (it keeps the old Missing marker); a volume whose representative file is fine marks all online.

Menu gate (deviation from the brief, on purpose): the "offline targets" fact is `PhotoActionTarget.offlineCount`, not a `PhotoActionContext` field,
because it is a property of the photos an action would act on (the context is app-wide busy state). The producer is the one snapshot
(`SmartPreviewSnapshot.offlineCount(ids:)`), read in `PhotoActionTarget.selection / menuBar / forCell`. Rules (model only, `PhotoActionMenu`):
Export disabled only when EVERY target photo is offline (a mixed batch exports the reachable ones; the rest surface as an alert through the
engine, per "not written is an alert"); Merge HDR / Panorama disabled when ANY is offline; Build disabled when none is reachable or a rename /
trash / merge / file tool runs; Discard disabled while the queue runs and for the open photo while it is offline. Enhance has no menu entry
here (the Editor's toolbar button belongs to batch 3): its engine guard still refuses.

Seams for batch 3 (the Editor)
- `catalog.offlineEditsStore()` / `catalog.offlineEditsFlusher()`: THE store and flusher. Do not construct a second flusher (a test pins ONE
  `PendingEditFlusher(` construction site in `Sources/UI/CatalogModel+SmartPreviews.swift` and none in CatalogModel / ContentView / PhotoAppApp).
- After every `enqueue` or `resolve`: call `catalog.noteOfflineEditsChanged()` so the badges and pending states follow.
- `catalog.smartPreviewSnapshot`: `offlinePhotoIDs`, `previewOwnerIDs`, `pending[editKey]`. `catalog.smartPreviews.probe` and `.store` are the
  injectable probe and preview store (tests assign them).
- `catalog.checkOfflineEditsNow()`: manual pass. Conflicts / needs-reconnect / failed writes post alert-class `.incomplete` feedback (deduplicated
  per session for automatic passes by `OfflineEditsFeedback`; a manual pass reports everything); a saved set is a `.done` toast. The "Reconnect
  folder" ACTION (the only place a panel may open) is NOT built here: the needs-reconnect alert only says what to do, and the chip says
  "Reconnect folder". It belongs next to the Editor's conflict prompt (keepOffline / keepDisk), also batch 3 or later.

Restored catalogs and the spool: `SpoolCleanupPolicy.shouldCleanOrphans` is false for ANY launch that carried a restore report (restored or
failed), and under XCTest. The cleanup that does run MOVES orphan payloads to `PendingEdits/Quarantine/` (copy, then remove the original: a pin
forbids `moveItem` in that file) and never deletes them; nothing prunes the quarantine. The cleanup runs after the first offline-edits pass, and
the store's own 10-minute grace applies.

Unverified (nothing below was run on a real drive or on screen)
- No real unplug / mount: the mount observers, the 1.5 s settle and the volume probe against a real `/Volumes/X` that disappears are untested
  (tests use a `/Volumes` name that cannot exist, which the real probe answers `.volumeOffline`).
- No RAW build (no RAW fixture; the RAW path is only the shared decoder), no timing of a build, no memory figure for a batch build.
- The chip's look and position, the Preferences section layout, the activity row with
  Cancel, the Library-menu items and the Photo-menu items have not been seen on screen.
- Build-on-import after a REAL Finder drop / watched-folder import (the hook is called from each registration path; the tests call the hook).
- Eviction under real sizes; the cap is applied at launch, after each run and when the Preferences cap changes.
- A Preferences > Smart Previews > Delete All while photos are offline removes their only stand-in (the dialog says so).

On-screen checklist
1. Import a folder with the preference OFF: no queue starts. Select 3 photos > Photo > Build Smart Previews: an activity row counts up, a "Built 3"
   toast appears, each cell shows a "Preview" chip. Press it again: "already in the queue" or an "up to date" toast, no rebuild.
2. Pause Smart Previews from the Library menu mid-run: the row says paused and nothing new starts; Resume continues; Cancel on the row stops after
   the photo in flight and says how many were not started (a warning toast).
3. Unplug a drive that holds catalogued photos: within about 2 s after the notification their cells show "Offline" (with "Preview" photos the
   chip reads Offline with the preview glyph); Export on only those photos is greyed out, Merge is greyed with any of them selected, Build is greyed.
4. Filter pop-up "Offline" shows exactly those photos; it appears in the full row only when something qualifies and in the Filters menu when narrow.
5. Preferences > Smart Previews: turn build-on-import on and import a small folder; change size and cap; Delete All asks first and the disk-used
   line returns to 0 bytes.
6. Library > Check for Offline Edits with nothing spooled: "no offline edits" toast. With a spooled edit and a changed sidecar: an alert that
   names the file and says both versions are kept; running it again from the menu shows it again, mounting a drive does not repeat it.
7. Quit and relaunch after a Restore Catalog from Backup: nothing in `PendingEdits/` is moved or deleted.

### Batch 5 review fixes
- An offline original is never statted after the probe says so (`statOriginal` seam, test counts calls).
- The cap uses a FRESH offline set (`computeSmartPreviewSnapshot`, the same bounded per-volume probe), never the published snapshot; with no fresh
  snapshot it evicts nothing. `refreshSmartPreviewSnapshot` now returns whether it published.
- The queue goes idle when nothing is left even if paused; an accepted enqueue after Cancel clears the stopped flag.
- Store file removal and Delete All run in a detached utility task; direct snapshot edits bump `snapshotGeneration`.
- Render tests: full row with the availability pop-up = 1076 pt (ran), collapsed row with 6 active filters = 494.5 pt (ran).

### Batch 5 second review fixes
- A refresh in flight when a direct owner edit happens re-applies the logged edit on top of its own result (`adjustLog`); it is never discarded
  because of an edit. Only a NEWER refresh supersedes an older one.
- Eviction re-reads the rows after the fresh-snapshot wait and deletes by (owner, cache key) (`deleteSmartPreviews(matching:)`), so a preview rebuilt
  meanwhile is kept with its file.
- Every file removal skips keys a current row references (read right before the removal; a failed read removes nothing). Discard, eviction,
  garbage collection and Delete All run inside `withSmartPreviewMaintenance`: builds asked for meanwhile are deferred and queued afterwards; discard,
  eviction and Delete All also refuse or skip while the queue runs.
- `SmartPreviewStore.garbageCollect(referencedKeys:)` is wired: at launch after the cap, and after discard and eviction (only while no build runs;
  recent `tmp/` files are kept by the store's own rule).
- `cancel` removes the dropped jobs from `total`.

## Join (batch 3 + batch 5)

- ONE `PendingEditStore` and ONE `PendingEditFlusher`, built by `CatalogModel.offlineEditsStore()` / `offlineEditsFlusher()`. The Editor's
  `SmartPreviewEnvironment.standard(database:store:spool:flusher:probe:didChange:)` REQUIRES them (no private fallback exists); tests use the
  memberwise initializer with their own doubles. Source pins: no `PendingEditFlusher(` in the Editor files, one construction site in the
  catalog extension. `SmartPreviewWiringModifier` installs the environment from the catalog and sets
  `catalog.smartPreviews.openPreviewEditKey`.
- The Editor tells the catalog (`env.didChange` -> `noteOfflineEditsChanged()`) after it spools an edit or finishes a switch / resolution.
- The launch / mount pass SKIPS the edit key the Editor has open on a preview (`reconcileAll(skippingProvider:)`, asked again before each
  key, so a photo opened mid-pass is skipped too).
- Spool base: the store NEVER invents a base (an earlier process-wide "last flushed fingerprint" registry was removed: it could hide a real
  conflict, e.g. flush P, reopen P on its preview at defaults, edit: the file still held P's edits and would have been overwritten). The
  Editor passes an explicit base for a NEW row: the fingerprint of the payload its current state comes from (the spool row it loaded, or
  the last payload it spooled), per preview session, cleared by every load. A flush writes exactly those bytes, so a file equal to it
  proves our own write landed (edit-after-flush in one session is clean). A fresh open with no spool row passes nil, so an existing
  sidecar is a `.baseUnknown` conflict. Tests: the reopen repro, the pass-flushed-first route, and the clean cases. A row that already
  exists keeps its own base; a newer payload left queued by `completeFlush` gets the flushed bytes' fingerprint in the same transaction.
- `noteOfflineEditsChanged()` is debounced (0.75 s by eye). `ProbeVolume.currentMounts` uses `getmntinfo_r_np` (caller-owned buffer).
- Editor Switch and the catalog's mount pass share one flusher instance, whose gate serialises them: a test runs both at once and the key
  is written exactly once.

## Sidecar snapshots (the offline baseline)

Problem it fixes: a photo that already had edits beside the original opened its preview at defaults (the edit file cannot be read while the
drive is away), the first offline edit spooled with base nil, and reconnect became `.conflict(.baseUnknown)` where Keep Offline REPLACED the
earlier edits.

Built
- `Migrations/022_preview_sidecar_snapshot.swift`: `preview_sidecar_snapshot` (editKey PK, photoId, ownerId, fileName NULL = "no edit file
  existed", fingerprint, capturedAt). NO foreign keys (like `pending_edit`), so `DeletedPhotoSnapshot.foreignKeyHandling` needs no entry
  (a test asserts the table has no FK to `photo`). One row per EDIT KEY: the master and each virtual copy of it (`ownerId` = the photo that
  owns the preview, i.e. the master). An absent baseline is a real row (fingerprint `PendingEditFingerprint.none`), not a missing row.
- `Sources/Catalog/SidecarSnapshot.swift`: the record, the pure `SidecarSnapshotDecision.decide` (store / recordAbsent / unchanged / remove)
  and the DB access incl. `pruneSidecarSnapshots`.
- `Sources/Rendering/SidecarSnapshotStore.swift`: content-addressed copies `<fingerprint>.json` (validated 64 lowercase hex), `apply(read)`
  (file written atomically BEFORE the row points at it; a replaced file is removed only when no row refers to it), `baseline(forEditKey:)`
  (`.unknown` / `.absent` / `.present(bytes, fingerprint)`; the bytes are re-hashed against the row, so a damaged file is `.unknown`),
  `cleanUp` (prune rows, then delete unreferenced valid-named files older than 10 min).
- `Sources/UI/CatalogModel+SidecarSnapshots.swift`: capture only while the original answers the bounded probe, inside the existing
  non-prompting folder grant (`SidecarPendingEditAccess`), reads off-main. Capture points: (1) `buildSmartPreview`, after a build AND when the
  build is skipped as already current; (2) every successful original-path edit save (`ImageDocumentModel.onSidecarSaved` /
  `onVersionSidecarSaved` -> `noteSidecarSaved`, debounced 1 s per edit key, only for a photo that has a preview or a baseline);
  (3) `refreshSidecarSnapshots` (single-flight) at launch after the offline-edit flush, after every mount / unmount settle, which also
  covers Paste Settings, another machine and a flush that just landed. An edit file that exists but is not a readable edit file REMOVES the
  baseline (no baseline is safer than a stale one).
- Editor (`ImageDocumentModel.load(from:previewRecord:)`): spool row first (as before); else the baseline (state + restored `_history`, base =
  the baseline's fingerprint, `previewOpenedFromBaseline`); else defaults and base nil. Never any store-level fallback. The chip does not say
  "waiting" for baseline edits (nothing is waiting). The banner's "not shown" line appears only without a baseline.
  `OfflineConflictText` `.baseUnknown` now means "this app had no copy of the saved edits".

Design deviation from the brief (a flaw found): the brief put the files under `SmartPreviews/Sidecars/`. `SmartPreviewStore.garbageCollect`
deletes every non-preview file inside its shard folders and `deleteAll` removes the whole folder, so snapshots there would be destroyed by
"Delete All Smart Previews" or the next GC, exactly when an offline edit may need them. They live in `Application Support/PhotoApp/SidecarSnapshots/`
instead (a test pins that it is outside the preview store).

Lifecycle rule (tested): a baseline row is pruned only when its owner has NO Smart Preview AND no `pending_edit` row exists for its key.
Discarding / evicting / deleting all previews therefore keeps a baseline a waiting offline edit depends on; the next cleanup after that edit
resolves removes it. Removing a photo from the catalog cascades nothing (no FK); the row is pruned by the same rule.

Remaining limits
- A capture read taken just before an online save may be applied after the save-triggered capture (two reads, no ordering across the
  scope window): the baseline can be one save stale until the next refresh pass. A stale baseline only ever yields a conflict at
  reconnect (disk differs from base), never an overwrite.
- A folder with no existing bookmark (no grant) is never captured; its preview opens as before (defaults, base nil, banner note).
- Previews built before this feature have no baseline until the first refresh pass runs while their drive is mounted.
- The refresh pass probes each previewed photo (bounded, sequential); its cost with thousands of previews was NOT measured.
- Edit sets of a virtual copy created AFTER the last capture have no baseline row until the next capture (then: defaults, base nil, safe).
- Offline edits made by this feature keep the whole `_history` of the baseline; a baseline whose history no longer matches its state is
  dropped by the normal rule (`HistoryArchive.decode(requiringCurrentState:)`).

On-screen checklist (not done; needs a real unmountable drive)
1. Edit a photo (Exposure) on an external drive, build its Smart Preview, unmount the drive, open the photo from the grid: the Exposure edit is
   shown, no "not shown" line in the banner, the chip is not "waiting".
2. Move another slider offline, reconnect, click Switch: no conflict sheet, the original opens with both edits and the undo history of the
   earlier session intact; the `.photoapp.json` holds both.
3. Repeat, but change the `.photoapp.json` by hand before Switch: the conflict sheet (changed) opens; the file is untouched until you choose.
4. A photo that never had edits: open its preview offline, edit, reconnect: clean write, no sheet. Create `.photoapp.json` by hand first: sheet.
5. Edit a previewed photo with the drive MOUNTED (preview exists), unmount, open the preview: it shows the newest edit.
6. A virtual copy with its own edits: its preview opens with the copy's edits, not the master's.
7. Discard Smart Previews / Delete All while an offline edit waits: reconnecting still flushes without a conflict.

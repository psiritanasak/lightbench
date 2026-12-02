# Smart Previews (offline editing): batches 1, 2, 4 and 5

Status: engine, pure layers and (batch 5) the build triggers, queue, badges, filter, preferences and the one offline-edit flusher.
No Editor integration yet (batch 3, built in parallel): nothing opens a photo from a preview or spools an edit.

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
- Resolution-dependent effects: Clarity, Texture, Dehaze, Sharpen, Noise Reduction, Grain, Defringe and Glow use radii that are
  fractions of the image size, so they look close but not identical at 2560 px; sharpening judgement on a preview is unreliable.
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

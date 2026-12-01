# Smart Previews (offline editing): batches 1, 2 and 4

Status: engine and pure layers only. No Editor integration, no UI, no build triggers. Nothing here is called by the app yet
except the three engine gates (Export, Enhance, Merge), which are live.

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

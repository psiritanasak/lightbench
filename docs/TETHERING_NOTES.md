# Tethered shooting v1 (Library ▸ Tether…)

Status: folder mode is built and tested; camera mode (ImageCaptureCore) is **UNVERIFIED ON HARDWARE** (no camera was available when it was written).

## What it does
A session watches a source for new photos. Each new photo is downloaded into a hidden temp file in the destination folder, size-checked, named with the
session's naming template (`NamingTemplate`: `{name} {seq} {date}…`; a RAW and its JPEG share one `{seq}`), optionally filed in date subfolders, published
without ever overwriting (`PhotoEnhancer.commitExclusively`), added to the Library, and then selected (or opened in the Editor, or just added).
Photos that arrive while another file tool is busy wait in a queue and are checked again every 3 s; they are never dropped. Stopping leaves the
not-yet-downloaded ones where they are. A failed photo is an alert (it was asked for and not written); the session carries on.

## Structure
- `Sources/Catalog/Tether.swift`: `TetherSource` protocol (events: `.device`, `.newFile(TetherRemoteFile)`, `.ended`), `TetherOptions`, `TetherNamer` (pure), status text.
- `Sources/Rendering/TetherIngest.swift`: stage → verify → name → commit.
- `Sources/Rendering/FolderTetherSource.swift`: a `FolderWatcher` over the folder a camera's own software writes into (tested with a real temp folder).
- `Sources/Rendering/CameraTetherSource.swift`: ImageCaptureCore (`ICDeviceBrowser`, `ICCameraDevice`, `requestDownloadFile`). Compiles; never run against a device.
- `Sources/UI/TetherModel.swift`, `TetherDialogModifier.swift`: flow, sheet (`SheetScaffold`), activity-strip row with Stop. Busy flags: `catalog.tetherBusy` (only while a photo is being added), `catalog.tetherSheetPresented`.
- Tests: `Tests/CatalogTests/TetherTests.swift` (a `FakeTetherSource` drives the model; source pins forbid any delete / move / overwrite API in the tether files).

## Spike findings (from the SDK headers on this machine, not from a device)
- `ICCameraDeviceDelegate.cameraDevice(_:didAdd:)` is the only item event. It fires for the card's existing files while the content catalog is read and
  for newly captured files afterwards; `deviceDidBecomeReady(withCompleteContentCatalog:)` marks the switch, which is how the baseline is told apart.
  Whether every camera reports a shutter capture through it is exactly what needs a real camera.
- The headers do not name an entitlement. `com.apple.security.device.usb` was added in `project.yml` as a GUESS; it was never tested with and without. If
  ImageCaptureCore finds no camera in the sandbox, that is the first thing to check (the camera entitlement is the other candidate).
- The headers also contain deletion (`requestDeleteFiles`, the delete-after-download option) and overwrite options. None of them is referenced; a test pins it.
- The download takes a directory and a file name, so the app downloads to a hidden temp name in the destination and publishes it itself.

## Limits
- One camera per session (the first found). No live view, no remote shutter, no camera settings.
- Folder mode copies: the watched folder keeps its files. The destination cannot be the watched folder or inside it.
- RAW+JPG "pairs" are only recognised by equal base names within one session.
- The camera's HEIF/JPEG conversion preference (`mediaPresentation`) is left at the device default.

## Round 2 additions
- Camera mode creates and starts its `ICDeviceBrowser` on the main actor (run loop); unverified on hardware.
- Pressing Stop during a download is counted as "not downloaded", never as a failure (no alert, no "failed" in the summary).
- Not guarded: turning on "Watch for New Photos" for the source folder AFTER a session has started.
- A hung folder copy (a network volume that went away) keeps the session finishing: the Stop summary stays pending and `tetherBusy` stays set until the OS call returns or fails.

## Review follow-ups (what changed, what is a known limit)
- The destination and the watched folder may not overlap in either direction (symlink-resolved, case-insensitive).
- Stop waits for a photo already being copied: the folders stay open and the summary is written after that photo is counted; a new session cannot start until then, and results carry the session token.
- Camera stop calls `cancelDownload()` and removes the staged file if the camera still writes it (UNVERIFIED on hardware).
- Sources start off the main thread (`TetherSource.start` is `async`; the folder source opens and lists the folder on a background queue).
- At session start, leftover `.<UUID>.tether.tmp` files at the top of the destination that are older than a minute are removed (exact name pattern, regular files only).
- Folder mode ignores anything that is not a regular file (a symlink is never copied).
- A folder that the Library also watches ("Watch for New Photos") is refused as a tether source.
- Hardening (2026-12-11), fixed: `{seq}` now continues across sessions (`TetherSequenceScan`: a template with exactly one `{seq}` is matched against the file names in the destination, including the date folders the commit step writes, and the session starts one past the highest number; the scan runs in the same off-main task as the stale-temp sweep; a template with no or several `{seq}` behaves as before); a RAW+JPG pair keeps ONE base name (`TetherNamer` remembers the final base of the first member, the partner tries it first; a first member also treats a base as taken when any extension already has it); a failed file is retried by the model itself (up to 3 attempts, at the back of the queue after `retryDelay`, a registration failure is NOT retried because the file is already saved), reported once as an alert after the last attempt and then handed back to the source as handled (`finished(success: true)`), `failedCount` counts only that final failure; a download abandoned by Stop is still neither a failure nor a retry.
- Known limits, not fixed: if a partner's shared name is taken by a foreign file AFTER its RAW was saved, the partner gets the next free " (N)" and the pair splits (the saved RAW is never renamed); the sequence scan reads every file name in the destination (and one or two folder levels for date folders), so a very large destination makes Start slower (not measured); a retry for a folder source happens inside the session, not through the watcher; the per-arrival catalog work (`registerCopiedPhotos` reads all photos, refreshes the Library, reads XMP, builds smart previews; `showNewest` may refresh once more) is NOT batched: batching would mean downloading several queued files before registering any, which delays the newest photo showing up, needs per-file failure accounting inside one registration and a flush on Stop, and there is no measurement showing the per-arrival cost matters. Its cost grows with the catalog and has not been measured.
- Hardening review follow-ups (2026-12-11): the `{seq}` scan refuses (old behaviour, restart at 1) a template with more than one `{name}` (a regular expression with several separated wildcards can take exponential time) or where `{name}` touches `{seq}` directly or through digit-only literal text (`DSC_1234` + 1 would be read as 12341); `{label}` and `{flag}` are always empty for a tethered photo, so they are left out of the pattern; the scan matches case-insensitively and NFC-normalised, and ignores numbers above 10^9 in foreign files. Known limits: the retry pause (`retryDelay`, 3 s) sleeps inside the drain loop, so other queued photos wait behind a failing one for that pause (a per-item "not before" time was not built); the template's literals are matched as written while the saved names are sanitised, so a template with characters the sanitiser strips may not continue its numbering; `TetherIngest.baseInUse` lists the whole destination folder on EVERY arrival (the check needs to see siblings of other extensions even when the plain name is free; unmeasured); a JPG whose RAW arrived in an EARLIER session now becomes "X (2).JPG" because `baseInUse` sees X.NEF (before this change it joined as X.JPG).
- Tether photos have no label and no flag, so `{label}` and `{flag}` are treated as empty by the scan (a destination holding `shoot--005` continues `shoot-{flag}-{seq}` at 6).

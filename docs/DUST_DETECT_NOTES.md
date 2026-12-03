# Detect Dust: draft D-entry (text only, not yet merged into IMPROVEMENTS.md)

## What was built

Retouch tab > "Detect Dust": proposes small dark round marks (sensor dust on sky, water, backdrops) as TRANSIENT candidates, shows them as thin rings on the photo, and "Accept All" turns them into heal spots in ONE undo step ("Detect Dust"). Candidates are never in `EditState`, history or a sidecar until accepted.

- `Sources/EditEngine/DustDetector.swift` (pure, no Core Image): luma, then a large-window background (median of 8 px block medians over an 11 x 11 block window, bilinearly upsampled, so it follows gradients and vignettes), `D = background - luma`, 3 x 3 mean, per-block MAD noise scale, z-score, 8-connected components at the loosest thresholds, then per-component checks (area 3 px up to a 0.02-of-short-side radius, principal-axis ratio <= 2, ellipse fill >= 0.6, ring smoothness just outside the mark, chroma shift <= 0.06, frame-edge clearance of 2 radii), non-max suppression (1.5 x radius sum), sorted by score. `requiredSensitivity` per candidate makes `select(_:sensitivity:existing:aspect:limit:)` a pure re-filter and a monotonic superset (a slider never re-detects). Also `DustCandidateSummary` (row wording, caption).
- `Sources/EditEngine/RetouchSourceSearch+Batch.swift`: `bestSources(in:for:existing:cap:)` runs `bestSource` per candidate (best first); every other candidate, every existing spot, and each accepted spot and its source circle are obstacles; candidates with no source are dropped and counted; cap = 50 minus existing.
- `RetouchSourceBitmap.make(from:longSide:)` (default stays 512); detection uses `DustDetector.detectionLongSide` = 1024.
- `ImageDocumentModel` (Detect Dust section): `detectDust()` (single-flight with Auto Straighten / Upright / Auto Crop, which now also refuse while dust is detecting; refuses while a load is in flight, off-identity geometry, or at the cap; `analysisGeneration` + `isLoadInFlight` staleness like `autoStraighten`; runs on `currentImage` with NO edits), `setDustSensitivity`, `acceptDetectedDust`, `clearDetectedDust`; seams `dustBitmapProvider`, `dustDetector`. The detection is cleared on photo change and, from `editState.didSet`, when `retouchSpots` change (add, delete, undo, redo) or geometry leaves identity.
- `RetouchOverlayGeometry.candidateRing` + rings in `RetouchSpotsOverlay` (`candidates:`, `Theme.warning`, `allowsHitTesting(false)`, follows zoom/pan through `displayedRect`, clipped to the pane).
- `AdjustTabView.dustSection`: Detect Dust button ("Detecting…" while running), then Sensitivity slider (identity = `DustDetector.defaultSensitivity`), "N candidates (M will fit)", Accept All, Clear Detected, and the caption "Finds small dark round marks on smooth areas such as sky. It will miss dust on texture, near edges, or near the frame border."

## By-eye thresholds (NOT measured on photographs)

Every number is a convention picked on drawn synthetic fixtures (smooth gradients, vignette, soft dark discs, seeded noise, hair line, horizon step, a textured patch). No accuracy is claimed.

- default sensitivity 0.4; peak z required = 7.5 - 4 s (3.5 at s = 1); mean darkening required = 0.045 - 0.03 s (perceptual luma units); loosest segmentation z >= 3.5 and D >= 0.012
- noise floor 0.004; background window 88 px at 1024 px; max radius 0.02 of the short side (a candidate's drawn radius = 1.25 x equivalent radius + 1.5 px, allowed up to 1.5 x the max)
- ring (1.5 r + 1 ... 2.5 r + 2): |mean| <= 0.35 contrast + 2 sigma, std <= 0.4 contrast + 2 sigma, at least 60% of the ring inside the frame
- clearance: 2.5 radii from existing spots, 2 radii from the frame edge

## Limits

- It proposes any small dark round thing: stars, birds, planes, a dark pupil, a button on sky. The rings are a preview; the user clears or deletes what is wrong.
- It misses dust on texture, close to an edge (the ring is not smooth), close to the frame border (no source ring fits), light spots (dark only), large or out-of-focus blobs, and anything under 3 px at the 1024 px detection size.
- Detection runs on the 1024 px bitmap of the UNEDITED image: RAW decode settings beyond what `currentImage` holds are not considered.
- Accept runs the batch source search on the main actor (up to 50 candidates, each a 64-position ring search); it was not timed.
- Up to 50 heal spots are costly at full resolution: docs/ROADMAP_HISTORY.md (about line 3008, Spot removal entry) records a render of an 8192x5464 source down to a 1600 px preview with the decode cached, where 50 spots took about 2.4-3.4 s. That is that run, not an export, and it was not re-measured for Detect Dust.
- "will fit" is the remaining spot room; candidates with no usable source are only discovered on Accept and reported then.
- Sources are chosen once at Accept; unlike a hand-placed spot, nothing re-searches later.
- Detection state is per session and per photo; it is not restored after undo/redo (undo of an Accept simply removes the spots).

## Not checked on screen (manual checklist)

1. Retouch tab at the 300 pt panel minimum and at 380 pt: Detect Dust button, Sensitivity row, count line, the Accept All / Clear Detected pair and the wrapped caption fit without clipping or shifting the panel.
2. Photo of sky with a few real dust spots: Detect Dust shows amber rings at the right places; the button reads "Detecting…" and is disabled meanwhile.
3. Sensitivity slider: rings appear/disappear live, never re-run the detector, higher shows more; double-click on the label resets to 40%.
4. Zoom in/pan with candidates shown: rings follow the picture and clip at the pane edge; Place Spots clicks still add/select spots (rings do not intercept).
5. Accept All: spots appear as "Spot n - Heal", the History panel shows ONE "Detect Dust" step, one Undo removes all; export looks repaired.
6. Staleness: add or delete a spot, undo, change Straighten/Crop/rotation, or switch photo: the rings and the slider row disappear.
7. Button disabled with non-identity geometry, at 50 spots, with no photo; the message alert for each refusal reads correctly.
8. A photo with 45+ spots: "N candidates (M will fit)" shows M below N; Accept reports the skipped ones.
9. Auto Straighten / Upright / Auto Crop buttons stay disabled while dust is detecting (and the reverse).
10. VoiceOver reads the button, the count line, Accept All Detected Dust, Clear Detected Dust.
11. Large (24 MP+) photo: time from press to rings.


## On-screen check, 2026-12-03 (throwaway Release build, SYNTHETIC images only: smooth sky gradient + noise + planted dark discs; no real photo)
- 1 PASS at the default panel width (about 300 pt; 380 pt NOT tried): button, Sensitivity row, count line, Accept All / Clear Detected pair and caption fit, no shift.
- 2 PASS for the rings (6 of 6 and 12 of 12 planted marks found, amber rings on the right places); the "Detecting..." state was NOT observed (detection finished before the first capture, under about 0.35 s even at 24 MP).
- 3 PASS: rings appear live and as a superset (faint-spot image: 2 at 40%, 3 at 69%, 6 at 96%; the first 2 stayed), reset icon shows off-default, a REAL double-click on the label resets to 40% (two quick synthetic clicks did not; the icon works too). Rings disappearing when the slider goes back down was not re-tested.
- 4 PARTIAL: at 332% zoom the ring follows the picture and clips at the pane edge. Pan NOT tested. Whether rings let a Place Spots click through is NOT confirmed (one click on a ring did not add a spot, a click on empty sky did; the ring click may have been mis-aimed).
- 5 PASS (export NOT checked): Accept All made "Spot 1-6 - Heal", the marks were healed in the picture, ONE undo removed all six, and after Redo the saved history is ['Opened', 'Detect Dust'] with 6 retouchSpots in the sidecar.
- 6 PARTIAL: adding a spot clears the rings and the Sensitivity row; a photo switch clears the detection (checked on the Retouch tab afterwards). Undo/redo and Straighten/Crop changes NOT tested.
- 7 PARTIAL: Detect Dust, Place Spots and Add Spot are disabled after Rotate Left with the amber hint "Reset crop, straighten, perspective, scale and flip to add or move spots. Existing spots still apply." (the hint does not mention ROTATION, a small wording gap); disabled at 50 spots (greyed behind the alert). No-photo case and the refusal alerts NOT seen.
- 8 PASS: a photo with 46 existing spots shows "6 candidates (4 will fit)"; Accept All adds 4 and shows an alert "Spot Removal: Added 4 spots. 2 detected marks were skipped (no usable source, or the spot limit)." (an alert, not a toast, because something asked for was not done).
- 9 NOT TESTED (detection is too quick to catch the disabled state).
- 10 NOT TESTED (VoiceOver needs a person).
- 11 PASS on a synthetic 6048x4032 (24.4 MP) JPEG (already decoded, no real RAW): rings and the full 12-candidate count were on screen in the first capture, 0.34 s after the press (this includes the automation's own click latency); Accept All of 12 spots also showed in the first capture, 0.33 s. NOT a real-photo or RAW timing.
- Observation (existing behaviour, not Detect Dust): View > Next Photo then Previous Photo returned the panel to the Edit tab. The first spot placed in a new folder raised the folder-access panel, as for any first edit.
- Still owed by hand: real sky photos with real dust (the thresholds were never tuned on photographs), items 4 (pan, click-through), 6 (undo/redo, straighten), 7 (no photo), 9, 10, a 380 pt panel.

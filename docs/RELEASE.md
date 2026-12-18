# Releasing Lightbench (direct distribution)

How to turn this repo into a signed, notarized app other people can open. The App Store route is at the end. Everything the repo can do
without your Apple account is already done and checked by `scripts/release.sh --check`.

## What is already in place
- App icon: the designer's Lightbench mark (half white / half amber disc over a bar; master SVG in `docs/icon/`), drawn on the macOS rounded tile by `scripts/make_app_icon.swift` into `Sources/App/Assets.xcassets` (re-run it to regenerate all ten sizes).
- Version: `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in `project.yml` (1.3.0 / build 4 at the 2026-11-05 release). Bump the build number for every notarized build.
- Category (`public.app-category.photography`), hardened runtime, App Sandbox + user-selected read-write file access.
- `ThirdPartyNotices.md` (GRDB MIT, libwebp BSD-3 with its PATENTS grant, Depth Anything V2 Small Apache-2.0 with its full text) is bundled in the app.
- **Universal build (arm64 + x86_64)**: every build the script makes passes `ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO`. The architectures are requested explicitly because a plain `xcodebuild build` can end up with the active architecture only: 1.5.0 shipped arm64-only (the release notes said so). The script fails if the app binary or any nested Mach-O lacks a slice (`lipo -archs`); do not build a release by hand with a bare `xcodebuild ... build`.
- `scripts/release.sh`: `--check` (preflight, no account needed; besides the bundle basics it checks both slices, the sandbox + USB entitlements, that libwebp is linked into both slices and that every `.cikernel` is bundled), `--unsigned` (shareable zip, no account), and the full archive → sign → notarize → staple → zip run.

## Decisions (made 2026-10-14)
1. **Copyright:** "Copyright © 2026 Praween Siritanasak" (`project.yml`). Done.
2. **Name: Lightbench** (`CFBundleDisplayName` / `CFBundleName` in `project.yml`; user-facing prompts read it through `Sources/App/AppInfo.swift`).
   A quick web search found no existing app by that name; that is NOT a trademark search — check before you promote it widely.
   The module name, `PhotoAppApp` and the **bundle identifier `com.photoapp.PhotoApp` are deliberately unchanged**: the bundle ID owns the sandbox container
   (the catalog, preferences and folder grants), so changing it would orphan an existing library and its folder permissions. Users never see the bundle ID.
   If you ever do change it, the catalog (`catalog.sqlite`) can be copied across, but every folder must be re-granted. (Even with the same ID, moving from a
   development/ad-hoc build to a Developer ID build changes the code signature; macOS 14+ may ask once before opening an existing container.)
3. **Depth model: shipped** (~50 MB; `scripts/fetch_depth_model.sh && xcodegen generate` before building a release).
4. **Mac App Store: not planned.** Distribution is direct download.

> Skipping the App Store does NOT remove the need for an Apple Developer ID if you want people to open the app without scary warnings: notarization
> (the thing that satisfies Gatekeeper) requires a paid Developer Program membership even for direct downloads. Without one, see the next section.

## Without a paid Apple account (`scripts/release.sh --unsigned`)
Builds the app ad-hoc signed and zips it as `build/unsigned/Lightbench-<version>-unsigned.zip` (a separate folder, so it never deletes a notarized zip).
**Zip hygiene (added 1.6.0):** the compiled depth model's `metadata.json` carries an extended attribute (`com.apple.TextEncoding`, written by the Core ML compile step; the source `.mlpackage` has none). `ditto -c -k` stored it as an AppleDouble `._metadata.json` entry, which a plain `unzip` or third-party extractor turns into a real file inside the sealed bundle, so `codesign --verify --deep --strict` failed ("a sealed resource is missing or invalid"). `release.sh` now strips xattrs (`xattr -cr`; the seal covers contents only, so no re-sign is needed) from the staged app before zipping (and before the notarization upload), zips with `--noextattr --norsrc` (`scripts/release.sh --selftest-zip` proves the gate rejects bad zips), and, in `--unsigned` and the full run, extracts the final zip with plain `unzip` and fails unless the seal verifies and there are no `._*` entries.
It runs fine on your own Mac. On someone else's Mac Gatekeeper blocks it (macOS 15: "Apple could not verify 'Lightbench' is free of malware…"; older
versions: "cannot be opened because the developer cannot be verified"), and the person must approve it once:
- macOS 14: Control-click (right-click) the app → Open → Open.
- macOS 15 and later: try to open it, then System Settings → Privacy & Security → scroll to "Lightbench was blocked" → **Open Anyway**.
- Or in Terminal, after moving the app to /Applications: `xattr -dr com.apple.quarantine /Applications/Lightbench.app`.
- Heads-up (not verified here): an ad-hoc build is identified by its code hash, so each NEW unsigned build — and later the Developer ID build — may make
  macOS 14+ ask "allow Lightbench to access data from other apps?" for its own container. Testers must allow it or the app cannot reach its library.
- This zip is the local ad-hoc build and may still carry the debug entitlement `get-task-allow`; harmless for testers, never notarizable.
That is acceptable for friends and testers, not for a public download. It also cannot be stapled or notarized later without the account.

## One-time Apple setup (only for the notarized route)
1. Join the Apple Developer Program (paid).
2. In Xcode → Settings → Accounts, add your Apple ID, then create a **Developer ID Application** certificate. Check with
   `security find-identity -v -p codesigning` (it must list "Developer ID Application: …").
3. Create an app-specific password at appleid.apple.com, then store notarization credentials once:
   `xcrun notarytool store-credentials "photoapp-notary" --apple-id <your id> --team-id <TEAMID> --password <app-specific-password>`
4. Find your 10-character Team ID (developer.apple.com → Membership).

## Each release
1. Set the version in `project.yml` (`MARKETING_VERSION`, and raise `CURRENT_PROJECT_VERSION`), `xcodegen generate`.
2. Full test suite green: `xcodebuild -scheme PhotoApp test`.
3. Preflight: `scripts/release.sh --check` (must end with PREFLIGHT PASSED).
4. `TEAM_ID=XXXXXXXXXX scripts/release.sh` — archives with your Developer ID, exports, re-checks the bundle (including that `get-task-allow` is absent),
   submits to Apple and waits, staples the ticket, verifies with `spctl`, and writes `build/release/Lightbench-<version>.zip`.
5. Do the clean-machine test below on THAT zip.
6. Tag the commit (`git tag v1.0.0`) and publish the zip (a GitHub release, your site, …) with the release notes below.

If notarization is rejected, `xcrun notarytool log <submission-id> --keychain-profile photoapp-notary` names the offending file. The usual causes are a
missing hardened runtime or secure timestamp (both set by the script) or an unsigned nested binary.

## Clean-machine test (never skip)
On a Mac (or a fresh macOS user account) that has never run Lightbench, with the downloaded zip (so Gatekeeper quarantines it as a user would see):
- Unzip, drag to Applications, open. There must be no "damaged" or "unidentified developer" dialog.
- First launch: the empty Library opens without a crash; Import Folder… works on a folder of JPEGs and a folder with your camera's RAW files.
- Quit and relaunch: the library and thumbnails are still there and a previously imported folder still opens (folder bookmarks survived).
- Edit a photo, quit, relaunch: the edit is restored (sidecar). Export a JPEG and open it elsewhere.
- Cull a few photos (Compare `C`, Survey `N`), Write Metadata to XMP on a copy of a folder, undo a rename.
- If you shipped the depth model: add a Depth mask to an HEIC with depth data and to a JPEG.

## Clean-machine check, simulated on the dev Mac (2026-10-16)
There was no second Mac, so this is a SIMULATION of a stranger's first launch of `build/unsigned/Lightbench-1.0.0-unsigned.zip`, not the real thing. What was done and found:
- Zip quarantined like a browser download, extracted into a fresh folder (the quarantine flag also put on the app). `codesign --verify --deep --strict`: valid. `spctl --assess`: **rejected** — as expected for an unsigned build; the person must use Control-click ▸ Open / Open Anyway (see above).
- Universal binary (`x86_64 arm64`), minimum macOS 14.0. Links only system libraries (the Swift runtime from `/usr/lib/swift`) plus the statically linked libwebp encoder (part of the executable, no extra file); no `Frameworks` folder needed; no `/Users/…`, DerivedData or project paths baked into the binary or Info.plist. All 20 `.cikernel` shaders, the depth model (48 MB), `GRDB_GRDB.bundle`, the icon and `ThirdPartyNotices.md` are in the bundle. Entitlements: sandbox + user-selected read-write (+ `get-task-allow`, expected for this ad-hoc build; never notarizable).
- First launch under a THROWAWAY bundle identifier (a copy re-signed ad hoc, so macOS made a brand-new sandbox container: no catalog, preferences or folder grants): the app ran, created `catalog.sqlite` with all 14 migrations applied and `integrity_check` ok, no crash report. Second launch: it took the launch backup into `Backups/` (`catalog-<stamp>.sqlite`), a valid catalog with 14 migrations — the backup feature working in a real sandbox. The throwaway container, preferences and copy were deleted; the real container was never touched.
- Note (2026-12-15): this record describes the build of 2026-10-16 (20 kernels, 14 migrations, no libwebp). The mention of the statically linked libwebp encoder in the first bullet was added later (commit 46815d0, 2026-12-09) and is not part of that run; WebP export and 4 of today's 24 kernels did not exist then.
- Intel code under Rosetta 2 (2026-10-16, same throwaway-bundle-id method plus `LSArchitecturePriority = x86_64` in the copy's Info.plist): `vmmap` reported `Code Type: X86-64 (translated)` for the running process; first launch created the catalog (14 migrations, `integrity_check` ok), second launch wrote a valid launch backup, no crash report either time. This exercises the x86_64 CODE on Apple-silicon hardware; it does NOT test an Intel GPU (Metal/MetalFX availability, Core ML speed, the depth model, Enhance's Lanczos fallback) or macOS 14. Nothing was driven in the UI.
- NOT covered, still needs a real clean Mac (or fresh macOS user): the Gatekeeper dialog flow itself; a real Intel Mac or macOS 14 (GPU-dependent features and speed); importing a real folder / RAW (no photos were used); the "allow access to data from other apps" prompt macOS 14+ may show for a changed signature; double-click / Dock / "Open With" paths; any UI interaction (nothing was driven).

## Intel smoke test under Rosetta 2 (`scripts/smoke_intel.sh`)
Repeatable version of the 2026-10-16 / 2026-12-18 hand check. `scripts/smoke_intel.sh [--wait N] [--check-catalog] <Lightbench.app | release.zip>` (zips are extracted with `ditto -x -k` into a fresh temp dir). It needs an Apple-silicon Mac with Rosetta 2 and a binary that has an x86_64 slice; otherwise it says so and exits 2 ("cannot run here", not a failure). It works on a throwaway COPY: new bundle id `com.photoapp.PhotoApp.intelcheck<epoch>` (so macOS makes a fresh sandbox container; the real `com.photoapp.PhotoApp` container is never touched), `LSArchitecturePriority = [x86_64]`, ad hoc re-sign with the original entitlements. It launches with `open -n`, waits N seconds (default 15), then checks: the process is still alive, `vmmap` says `Code Type: X86-64 (translated)`, no new `.ips` crash report for the executable appeared during the run, and with `--check-catalog` that the throwaway container got a `catalog.sqlite`. An exit trap kills only the pid it found, and deletes the throwaway container, preferences plist and temp copy. Exit 0 = PASS, 1 = FAIL, 2 = cannot run. No screen capture, clicks or keystrokes.
It does NOT prove: anything about an Intel GPU (Metal/MetalFX availability, Core ML speed, the depth model, Enhance's Lanczos fallback), macOS 14, real-Intel speed, Gatekeeper / "Open Anyway" dialogs, the macOS 14+ "data from other apps" prompt, or any UI behaviour (nothing is driven; the app only has to start and stay up). Run on 1.6.0 unsigned zip: PASS (2026-12-18).

## Universal build check (2026-12-15, for 1.6.0, nothing shipped)
A throwaway `xcodebuild -configuration Release -destination 'generic/platform=macOS' ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO` into a scratch derivedData was used to prove GRDB and libwebp compile for both slices; result: BUILD SUCCEEDED, `lipo -archs` on the app binary = `x86_64 arm64`, libwebp's `WebPEncode` present in both slices, all 24 `.cikernel` files bundled (the scratch build had no depth model: `Models/` is gitignored). The Intel slice is compiled, not run on Intel hardware.

## Release routine used for the unsigned releases (1.0.0 to 1.5.0)
Bump the two version keys in `project.yml`, write `docs/RELEASE_NOTES_<version>.md` (only claims that were actually checked), commit "Release X: bump version, add release notes", run `scripts/release.sh --unsigned`, `release.sh` now verifies the zip itself (plain `unzip` + `codesign --verify --deep --strict`, no `._*` entries), push, then `gh release create vX build/unsigned/<zip> --target master --notes-file docs/RELEASE_NOTES_<version>.md`. To install the result on the dev Mac: first extract the zip with `ditto -x -k <zip> <dir>` (or `unzip`; `verify_zip` deletes its own extract), quit the app, replace `/Applications/Lightbench.app` from that extract, remove the quarantine attribute. Put Back in the Finder restores a file the app trashed (checked 2026-11-09 with `FileManager.trashItem`).

## Release notes: set expectations
- RAW support runs on Apple's decoder (`CIRAWFilter`); it has been exercised with Nikon D610 files only.
- Drag a folder or photo onto the window, or use Open With / the Dock icon, to import a folder or open a photo. Lightbench is an ALTERNATE handler, so it never becomes the default app for images. (Not live-verified at the time of writing: check it on the clean-machine test, including a cold launch by dropping a folder on the Dock icon.)
- Panorama merge and 3+ frame HDR brackets have had little real-world testing; Merge writes a new TIFF and never touches the originals.
- The Shadows/Highlights/Black Point/Whites curve is now kept from bending backwards at extreme slider combinations (D64, fixed 2026-10-16); edits that never did are unchanged. Extreme combinations of two or more of those sliders are eased back, by up to about 40% of the slider values in the worst corners (the common case, e.g. Highlights +1 with Shadows +1, by under 3%).
- The app never uploads anything; the catalog, thumbnails and sidecars stay on the Mac. Originals are never modified.

## Mac App Store instead
Different requirements: an App Store distribution certificate and provisioning profile, App Store Connect listing (screenshots, description, privacy
answers), `method` = `app-store-connect` in the export options, and review. The sandbox entitlements are already App-Store-shaped. The
unverified open-from-Finder path and the name are the likeliest review friction. `scripts/release.sh` does NOT cover this route.

# Lightbench

A native macOS photo editor with a library, in the spirit of Lightroom. Edits are **non-destructive**: your original files are never modified, and every edit is stored as a small set of parameters that is rendered live on the GPU.

> Lightbench is a personal project. It is not signed or notarized yet, so macOS asks you to approve it once (see [Install](#install)).

## What it does

- **Library:** import folders (or copy photos from a card into your library), thumbnail grid, ratings, Pick/Reject flags, colour labels, keywords, Recently Deleted (restore a trashed photo's ratings, keywords and collections), editable title / caption / creator / copyright (⌘I in the Library, and an Info button in the Editor; searchable, optionally written into exported files and `.xmp` sidecars), collections and Smart Collections, search (`iso:>800 camera:d610 rating:>3 …`), duplicate detection, Auto Stack (bursts and near-identical shots collapse into stacks), people grouping, batch rename, XMP sidecar read/write, catalog backup and restore.
- **Editor:** exposure, contrast, tone curve (with per-channel curves, plus a targeted drag-on-the-photo tool for the curve, Selective Color and B&W Mix), white balance, colour, selective colour, point colour, black & white mix, colour grading wheels, texture, clarity, dehaze, noise reduction, sharpening, grain, vignette, defringe, crop, rotate 90° (⌘[ / ⌘]), straighten, perspective, Auto Straighten and Upright (with Auto Crop to trim the empty corners), spot removal, red-eye, looks (including your own `.cube` LUTs), styles and presets.
- **Local adjustments:** radial, linear, brush, luminance, colour, subject and depth masks, which can be combined.
- **RAW:** decoded through Core Image's RAW engine (tested with Nikon D610 files). The Library shows the camera's embedded preview in a RAW's cell while the real render is still being made (switch in Preferences).
- **Lightroom settings import:** read a Lightroom/Camera Raw `.xmp` into the open photo as one undo step (approximate: only Exposure has been checked against Lightroom).
- **Virtual copies:** several edit versions of one photo, sharing one file.
- **People:** on-device face detection, grouping and naming (nothing leaves your Mac and nothing is written to your photos); an optional pass finds the many small faces in group photos, and Select Similar ticks look-alike faces for you to review before assigning them.
- **Cull mode:** single photo, compare and survey views for fast picking.
- **Merge and export:** HDR and panorama merge, super-resolution enhance, and export to JPEG, HEIC, PNG or TIFF with colour space, sharpening, metadata, text or logo watermark, naming templates and an optional file-size limit for JPEG/HEIC, or copy the original files unchanged.

Your edits live next to each photo in a `<photo>.photoapp.json` file (virtual copies add `<photo>.<key>.photoapp.json`). The catalog (ratings, keywords, collections) lives in the app's own container. Nothing is written into your original files. The only deliberate exception is the explicit, confirmed **Move to Trash** (and the optional "move originals" mode of Copy Photos), which always goes to the Finder's Trash and never deletes permanently.

## Requirements

- macOS 14 (Sonoma) or newer
- Developed and tested on an Apple Silicon Mac (M1). Release builds contain both Apple silicon and Intel code (1.5.0 was arm64 only); the Intel code has not been run on an Intel Mac.

## Install

### Download the app

1. Open the [Releases page](https://github.com/psiritanasak/lightbench/releases) and download the latest `Lightbench-<version>-unsigned.zip`.
2. Double-click the zip to unpack it, then drag **Lightbench.app** into your **Applications** folder.
3. The app is not notarized by Apple, so macOS blocks it the first time. Approve it once:
   - **macOS 15 and later:** try to open Lightbench, then go to **System Settings ▸ Privacy & Security**, scroll down to "Lightbench was blocked", and click **Open Anyway**.
   - **macOS 14:** Control-click (right-click) Lightbench in Applications, choose **Open**, then **Open** again.
   - **Or in Terminal:** `xattr -dr com.apple.quarantine /Applications/Lightbench.app`
4. If macOS asks whether Lightbench may access data from other apps, choose **Allow**. Without it the app cannot reach its own library.

On first use, Lightbench asks you to pick the folders that hold your photos (macOS sandbox rules). It only reads and writes inside folders you grant.

### Update

Download the newer zip and replace the app in Applications. Your library and edits stay where they are. Before a new version upgrades the catalog, the app writes a backup into `Application Support/PhotoApp/Backups/`.

## Build from source

You need an Xcode that supports Swift 6 (the project is built here with Xcode 27) and [XcodeGen](https://github.com/yonaskolb/XcodeGen).

```sh
brew install xcodegen
git clone https://github.com/psiritanasak/lightbench.git
cd lightbench
xcodegen generate                 # creates PhotoApp.xcodeproj (it is not committed)
xcodebuild -scheme PhotoApp build # or open PhotoApp.xcodeproj in Xcode and press Run
```

Run the tests with `xcodebuild -scheme PhotoApp test` (the full suite takes several minutes and opens the app as its test host).

### Optional: depth model

The **Depth** mask can use a small depth model (Depth Anything V2 Small, Apache-2.0, about 50 MB). It is not in the repository. Without it the app builds and runs, and the Depth mask only offers the depth data embedded in iPhone photos. To include it:

```sh
scripts/fetch_depth_model.sh && xcodegen generate
```

### Making a release zip

`scripts/release.sh --unsigned` builds a shareable ad-hoc signed zip. The signed and notarized route needs a paid Apple Developer account; see [docs/RELEASE.md](docs/RELEASE.md).

## Privacy

Everything runs on your Mac. Lightbench has no accounts, no analytics and no network access for editing. Face grouping, subject masks and duplicate detection use on-device Apple frameworks, and face data stays in the catalog.

## License

[MIT](LICENSE). Third-party components (GRDB, Depth Anything V2 Small) are listed in [ThirdPartyNotices.md](ThirdPartyNotices.md).

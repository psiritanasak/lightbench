# Lightbench 1.6.0

Everything in 1.5.0, plus the items below. Your original files are still never modified (the one deliberate exception is the explicit, confirmed "Move to Trash"), and nothing is uploaded.

Requires macOS 14 or later. This build is **universal**: it contains both Apple silicon (arm64) and Intel (x86_64) code (1.5.0 was arm64 only). The Intel slice was **compiled and checked with `lipo`, but not run**: not on an Intel Mac, and not under Rosetta 2 for this release. It has only been used on an Apple silicon Mac.

## Installing this build (unsigned)
This download is **not notarized**, so macOS blocks the first launch.
1. Unzip and drag `Lightbench.app` to Applications (replace the old one when updating; your library and edits stay where they are).
2. Open it once and dismiss the warning.
3. Open System Settings ▸ Privacy & Security, scroll down and click **Open Anyway**, then confirm. (macOS 14: Control-click the app ▸ Open instead. Or run `xattr -dr com.apple.quarantine /Applications/Lightbench.app` in Terminal.)
4. If macOS asks whether Lightbench may access data from other apps, choose Allow.

The catalog format is unchanged since 1.5.0 (no new migration), so your library opens as it is.

## What's new

**Export: AVIF, WebP and HDR**
- **AVIF** is offered in the Export format list only on a Mac whose system can write it (macOS 14 cannot, so the option does not appear there). Quality is capped at 98% because the system encoder refuses 100%.
- **WebP**: quality, colour profile, EXIF/XMP and transparency. ImageIO cannot write WebP on any Mac, so Lightbench now includes Google's libwebp encoder (BSD-3-Clause with Google's patent grant; the licence is in Help ▸ Third-Party Licences). It is the first C dependency.
- **HDR export**: a **Dynamic range** row (HEIC only, rendered exports) writes a 10-bit **PQ or HLG HEIC**. The row appears only where the system passes a test encode. HDR is not combined with a file-size limit. Values above white are capped at 4.0 times white (a by-eye convention, no soft knee).
- DNG and JPEG XL cannot be written and were not built.

**Focus stacking**
- Library ▸ Merge ▸ **Merge to Focus Stack…** merges a series shot at different focus distances into one sharp picture (sharpness-weighted, written as a new file; originals untouched). Auto-align needs some coarse structure in the frames to lock on to.

**Tethered shooting**
- Library ▸ **Tether…** brings photos into the Library as they arrive. **Folder mode** (watch a folder your camera software writes into) is the tested path: numbering continues across sessions, a RAW+JPG pair keeps one name, failed files are retried and reported once.
- **Camera mode (a camera connected over USB) is UNVERIFIED on hardware**: it was written against Apple's headers and never run against a camera. The USB entitlement it needs (`com.apple.security.device.usb`) is a guess and was never tested with and without.

**Relocate Folder**
- Right-click a folder that moved on disk (it shows a missing mark) ▸ **Relocate Folder…** previews and re-points the catalog to the new location, keeping ratings, edits and collections.

**Zoom while cropping**
- On the Crop tab, **Z** zooms the picture while the crop overlay follows it.

**HDR on screen and in files (new, opt-in, NOT verified on an HDR display)**
- **HDR preview**: Preferences ▸ Editor ▸ **HDR preview** (off by default, available only when your display reports HDR headroom) lets the Editor show highlights above white. Turning it off restores the ordinary look exactly.
- **HDR gain map export**: the Export **Dynamic range** row also offers **HDR gain map (SDR compatible)** for rendered **HEIC and JPEG**: an ordinary SDR picture plus an HDR gain map, so HDR-aware apps (for example Photos) should show highlights above white on an HDR display and other apps should show the normal SDR picture. It appears only where the system passes a test encode (macOS 15 or later). Not combined with a file-size limit.

**Safer catalog**
- **Catalog health and repair**: File ▸ **Check Catalog Health…** (also a quiet daily check) finds a damaged catalog; a **Repair Catalog** sheet can restore a backup or recover what is readable into a fresh catalog, always keeping the old one. If the catalog cannot be opened at all, the Library now says so and offers Restore, Repair and Show in Finder.
- **Background Tasks** (Library ▸ Background Tasks…): see and pause or stop Smart Previews, the metadata scan, and face and duplicate scans; automatic work is held in Low Power Mode, under serious heat, or when you choose Pause all (work you start yourself is never held).
- **Smart Previews catch-up**: previews that were held or never built are built at the next launch (only with build-on-import on); Stop and Pause do not survive a relaunch.

**Smaller changes**
- Sheets never grow wider than their window, the Export, People, Duplicates and Recently Deleted sheets fit the default window with their buttons visible, and the main window now has a minimum content height of 412 pt.
- Export errors for AVIF/WebP name the photo.
- Watched folders: early reports and files of a temporarily absent folder are kept, Finder-hidden files are skipped, and the "some dropped files" notice is an alert, not a toast.
- A Rename clicked in the sidebar while a new name is being saved is queued and runs afterwards.
- Sheet status lines pick their tone (info / caution / error) from more of the app's failure wordings, including curly apostrophes.

## Good to know
- **Checked on screen** (test builds, scratch photos): AVIF export; the Export, People, Duplicates and Recently Deleted sheets keeping their buttons visible at the default window, and Duplicates (with a populated list), (empty) People and Recently Deleted at 900 x 412; folder-mode tethering; the queued sidebar Rename; Relocate Folder on a scratch folder tree; the core paths of Zoom while cropping (Z in and out, handle drags and the picture's pan with the overlay following, Rotate Right at 200%).
- **Not checked:** WebP and AVIF files opened in other apps; populated People and Recently Deleted lists at the narrow window; HDR export, the HDR preview and the HDR gain map export (none checked on an HDR display or opened in other apps); Focus stacking on real photographs (synthetic frames only; a fixture with only fine detail failed to align frames two focus steps apart); camera-mode tethering (never run against a camera); on the Crop tab: Space + drag, arrow-key pan, scroll and pinch zoom, corner handles in a narrow pane; a sheet does not follow a resize of its window while it is open.
- Zoom while cropping, known limit: with no crop yet and zoom above 100% a plain drag does nothing (pan with Space + drag or the arrow keys).
- Checked on screen in test builds with scratch data: the open-failed screen and Repair sheet (Recover What Is Readable, Restore, Quit Now), the Background Tasks popover (Pause, Resume, Stop, Pause all). Not checked: Low Power Mode and heat holds, the Smart Previews catch-up on screen, camera tethering.
- Intel: see the line at the top; nothing was tested on an Intel GPU, on macOS 14, or for speed.
- Everything listed under "Good to know" in the earlier notes still applies (RAW tested with Nikon D610 files only, slow Clarity + Dehaze on very large images, little real-world testing of panorama and 3+ frame HDR merges).

# Lightbench 1.5.0

Everything in 1.4.0, plus the items below. Your original files are still never modified (the one deliberate exception is the explicit, confirmed "Move to Trash"), and nothing is uploaded.

Requires macOS 14 or later and an **Apple silicon Mac** (this build contains only the arm64 code, checked with `lipo`; it will not run on an Intel Mac). It has only been tested on an Apple silicon Mac.

## Installing this build (unsigned)
This download is **not notarized**, so macOS blocks the first launch.
1. Unzip and drag `Lightbench.app` to Applications (replace the old one when updating; your library and edits stay where they are).
2. Open it once and dismiss the warning.
3. Open System Settings ▸ Privacy & Security, scroll down and click **Open Anyway**, then confirm. (macOS 14: Control-click the app ▸ Open instead. Or run `xattr -dr com.apple.quarantine /Applications/Lightbench.app` in Terminal.)
4. If macOS asks whether Lightbench may access data from other apps, choose Allow.

Before the catalog is upgraded to this version, the app writes a backup into `Application Support/PhotoApp/Backups/`.

## What's new

**Smart Previews: edit while the drive is away**
- Select photos and choose **Photo ▸ Build Smart Previews** (also in the right-click menu). Each photo gets a small stand-in picture (2560 px by default, stored in the app's own folder, never next to your photos).
- When a photo's drive is not connected, the photo opens on its Smart Preview with a banner, and the **sliders still work**. Edits wait in a queue; the photo shows a clock badge and the chip says how many edits are waiting.
- A photo that already had saved edits opens with them, so you carry on from where you were.
- When the drive comes back, an **"Original available – Switch"** button appears. Nothing changes until you click it: the full-size photo opens and your offline edits are written to its edit file. If that edit file was changed in the meantime, a sheet asks which version to keep (nothing is overwritten without asking, and a copy is kept before anything is replaced).
- Tools that need the full-size photo (RAW controls, Auto, Upright, Spots, Subject and Depth masks, Dust, Enhance) are greyed out on a preview. Export refuses an offline photo and never exports the preview.
- Library: a "Preview" / "Offline" badge on thumbnails, an availability filter, and Library ▸ Check for Offline Edits. Preferences ▸ Smart Previews: build on import (off by default), preview size, size limit (default 5 GB), disk use and Delete All.

**Detect Dust**
- Retouch ▸ **Detect Dust** proposes small dark round marks on smooth areas (sensor dust on sky, water, backdrops) as thin amber rings. A Sensitivity slider shows more or fewer rings live; **Accept All** turns them into heal spots in one undo step, and **Clear Detected** drops them.
- It finds any small dark round thing (a bird, a star), so look at the rings before accepting. It misses dust on texture, near edges and near the frame border.

**Away drives**
- Opening the app no longer mounts a disk image or reconnects a network share just to read a saved folder permission, and a folder permission is kept when its drive is away. Folders re-activate when the drive appears.
- Actions on photos whose drive is not connected (Paste, XMP, Trash, Rename and so on) now say "drive not connected" instead of showing a permission panel for a folder that does not exist.

## Good to know
- Checked on screen on a test build with test images: building Smart Previews, opening a preview with its saved edits, editing offline, the Switch, the conflict sheet (Keep Saved), an edit surviving a forced quit, and Detect Dust on synthetic skies. **Not checked:** a RAW photo on a preview, the conflict sheet's "Keep the edits made offline", a denied folder permission, relaunching while a physical drive is still unplugged, and Detect Dust on real photographs (its thresholds were set on drawn test images, not tuned on real dust).
- Edits made on a preview use the preview's pixels: fine detail (sharpening, noise reduction, grain) can look slightly different on the full-size photo. The banner says so.
- If a photo's original drive is unplugged while the original is already open (not a preview), edits stay in memory only; the amber chip and one alert say so.
- Everything listed under "Good to know" in the earlier notes still applies (RAW tested with Nikon D610 files only, slow Clarity + Dehaze on very large images, little real-world testing of panorama and 3+ frame HDR merges).

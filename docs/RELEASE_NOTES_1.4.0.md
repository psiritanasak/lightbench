# Lightbench 1.4.0

Everything in 1.3.0, plus the items below. Your original files are still never modified (the one deliberate exception is the explicit, confirmed "Move to Trash"), and nothing is uploaded.

Requires macOS 14 or later. The app is built for Apple silicon and Intel; it has only been tested on an Apple silicon Mac.

## Installing this build (unsigned)
This download is **not notarized**, so macOS blocks the first launch.
1. Unzip and drag `Lightbench.app` to Applications (replace the old one when updating; your library and edits stay where they are).
2. Open it once and dismiss the warning.
3. Open System Settings ▸ Privacy & Security, scroll down and click **Open Anyway**, then confirm. (macOS 14: Control-click the app ▸ Open instead. Or run `xattr -dr com.apple.quarantine /Applications/Lightbench.app` in Terminal.)
4. If macOS asks whether Lightbench may access data from other apps, choose Allow.

Before the catalog is upgraded to this version, the app writes a backup into `Application Support/PhotoApp/Backups/`.

## What's new

**Editing**
- **Parametric tone curve** (Curve ▸ Parametric): four region sliders with draggable splits, beside the existing point curve.
- **Calibration**: shadows tint and red/green/blue primary hue and saturation.
- **Point Color Variance**: evens out or spreads the colours inside a picked range.
- **Pinch to zoom** in the Editor, around the pointer.
- **Lightroom import** now also maps Camera Raw Parametric and Calibration settings.

**Copy / Paste Settings**
- **Choose what to paste**: the Paste Settings sheet has a checkbox per group (Light, Curve, Color, …). By default it carries what it always did; geometry, Calibration and Point Color are opt-in.
- **Undo Paste** (Photo menu) restores the photos a batch paste changed, as long as they have not been edited since.
- **Copy Settings from a Library photo** reads that photo's saved edits, without opening it.

**Library**
- **Info panel** (View ▸ Show Info Panel, ⌥⌘I): rating, flag, label, title and caption can be edited in place; with several photos selected it shows a summary.
- **Watched folders**: right-click a folder ▸ Watch for New Photos, and new photos copied into it are imported automatically.
- **Smart Collections can save the Person filter** as a criterion.
- **Dropping several photos** from Finder imports them all.
- **Sidebar**: photo counts, rename in place, and drag photos from the grid onto a collection.
- **Interface**: one layout for all sheets, a tidier Library filter bar, new menus and shortcuts, and collapsible tool panels.

## Good to know
- Checked on screen on a test build: watched folders, Undo Paste, the Paste Settings sheet, the info panel's editing and Copy Settings from a Library photo. Not checked by hand: pinch on a trackpad, Smart Collections with a Person criterion (needs real faces), and a real Finder drag.
- Smart Collections saved with a Person criterion show every photo in older versions, which ignore it.
- Everything listed under "Good to know" in the earlier notes still applies (RAW tested with Nikon D610 files only, slow Clarity + Dehaze on very large images, little real-world testing of panorama and 3+ frame HDR merges).

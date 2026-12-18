#!/bin/bash
# Release helper for Lightbench (internal target name: PhotoApp; direct distribution: Developer ID signing + Apple notarization).
#
#   scripts/release.sh --check     Preflight that needs NO Apple account: builds Release (ad-hoc signed, UNIVERSAL arm64 + x86_64) and verifies what a
#                                  shippable bundle must contain (icon, notices, version, hardened runtime, sandbox + USB entitlements, depth model,
#                                  both architecture slices in the app and every nested binary, libwebp, every .cikernel). Run it any time.
#   scripts/release.sh --selftest-zip  Proves the final zip gate (verify_zip) rejects AppleDouble zips and accepts a clean one. No build.
#   scripts/release.sh --unsigned  NO paid account: runs the preflight, then zips the ad-hoc-signed app as build/unsigned/<Name>-<version>-unsigned.zip.
#                                  Gatekeeper blocks it on other Macs until the user approves it once (macOS 15+: System Settings → Privacy &
#                                  Security → Open Anyway; see docs/RELEASE.md). Written to build/unsigned/ so it never deletes a notarized zip.
#   scripts/release.sh             Archive, sign with your Developer ID, notarize, staple, verify, and write build/release/<Name>-<version>.zip.
#
# Needs for the full run (see docs/RELEASE.md): an Apple Developer Program membership, a "Developer ID Application" certificate in your login
# keychain, and a notarytool keychain profile created once with
#   xcrun notarytool store-credentials "photoapp-notary" --apple-id <id> --team-id <TEAMID> --password <app-specific-password>
# Environment:
#   TEAM_ID         your 10-character Apple team id                        (required for the full run)
#   NOTARY_PROFILE  the notarytool keychain profile name  (default: photoapp-notary)
#   SIGN_IDENTITY   certificate name                      (default: "Developer ID Application"; if your keychain holds certificates for
#                   more than one team, use the full name, e.g. "Developer ID Application: Your Name (TEAMID)")
set -euo pipefail

cd "$(dirname "$0")/.."
MODE="release"
[ "${1:-}" = "--check" ] && MODE="check"
[ "${1:-}" = "--unsigned" ] && MODE="unsigned"
NOTARY_PROFILE="${NOTARY_PROFILE:-photoapp-notary}"
SIGN_IDENTITY="${SIGN_IDENTITY:-Developer ID Application}"
OUT="build/release"
FAILED=0
# Every build that can ship is UNIVERSAL: both slices are requested explicitly (a plain `xcodebuild build` can be limited to the active
# architecture; 1.5.0 shipped arm64-only) and verified with `lipo` below. -destination is the one the universal build was proven with.
ARCH_ARGS=(-destination "generic/platform=macOS" ARCHS="arm64 x86_64" ONLY_ACTIVE_ARCH=NO)
WANT_ARCHS="arm64 x86_64"

say()  { printf '\n== %s\n' "$*"; }
ok()   { printf '   ok    %s\n' "$*"; }
bad()  { printf '   FAIL  %s\n' "$*"; FAILED=1; }
need() { command -v "$1" >/dev/null 2>&1 || { echo "missing tool: $1" >&2; exit 2; }; }

need xcodegen; need xcodebuild; need codesign; need lipo; need nm; need file; need /usr/libexec/PlistBuddy

# --- the checks both modes share, run against a built .app -----------------------------------------------------------------------------
verify_bundle() {
    local app="$1"
    local strict_debug="${2:-no}"   # get-task-allow comes from the local dev signature: a hard failure only for the real Developer ID export
    local webp_symbol_file="${3:-}" webp_note=""   # strict mode: the file whose symbol table is searched (the archive's dSYM)
    [ "$strict_debug" = "yes" ] && webp_note=" [in the dSYM: the shipped binary is stripped]"
    say "Bundle checks: $app"
    local plist="$app/Contents/Info.plist"
    pb() { /usr/libexec/PlistBuddy -c "Print :$1" "$plist" 2>/dev/null || true; }

    [ -n "$(pb CFBundleShortVersionString)" ] && [ "$(pb CFBundleShortVersionString)" != '$(MARKETING_VERSION)' ] && ok "version $(pb CFBundleShortVersionString) (build $(pb CFBundleVersion))" || bad "version strings missing or unexpanded"
    [ -f "$app/Contents/Resources/AppIcon.icns" ] && ok "app icon present" || bad "AppIcon.icns missing (Assets.xcassets / ASSETCATALOG_COMPILER_APPICON_NAME)"
    [ -f "$app/Contents/Resources/ThirdPartyNotices.md" ] && ok "third-party notices bundled" || bad "ThirdPartyNotices.md not bundled"
    [ "$(pb LSApplicationCategoryType)" != "" ] && ok "category $(pb LSApplicationCategoryType)" || bad "LSApplicationCategoryType missing"
    [ -n "$(pb NSHumanReadableCopyright)" ] && ok "copyright string set" || bad "NSHumanReadableCopyright is EMPTY — set it in project.yml (your name/company)"
    [ -d "$app/Contents/Resources/DepthAnythingV2SmallF16.mlmodelc" ] && ok "depth model bundled (Depth Range mask uses the model)" \
        || echo "   note  depth model not bundled: Depth Range falls back to embedded iPhone depth only (run scripts/fetch_depth_model.sh && xcodegen generate to include it)"

    # Architectures: the app binary and EVERY nested Mach-O (frameworks, dylibs, helpers, XPC) must carry both slices.
    local exe="$app/Contents/MacOS/$(pb CFBundleExecutable)" macho n=0 a got want
    want="$(echo $WANT_ARCHS | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')"
    while IFS= read -r -d '' macho; do
        file -b "$macho" 2>/dev/null | grep -q "Mach-O" || continue
        n=$((n+1))
        got="$(lipo -archs "$macho" 2>&1 | tr ' ' '\n' | sort | tr '\n' ' ' | sed 's/ $//')" || true
        [ "$got" = "$want" ] && ok "slices [$got]: ${macho#$app/}" || bad "slices [$got] (need $WANT_ARCHS): ${macho#$app/}"
    done < <(find "$app/Contents" -type f \( -name "*.dylib" -o -path "*/Frameworks/*" -o -path "*/XPCServices/*" -o -path "*/Helpers/*" -o -path "*/MacOS/*" \) -print0 2>/dev/null)
    [ "$n" -ge 1 ] || bad "no Mach-O found to check"
    # libwebp is linked statically (SwiftPM): its encoder must be inside the executable, for both slices. The symbol table is only checked
    # on UNSTRIPPED builds (--check / --unsigned): the Developer ID archive is stripped (STRIP_STYLE=all), so there it is checked in the dSYM.
    local syms
    for a in $WANT_ARCHS; do
        if [ "$strict_debug" = "yes" ]; then
            syms="$(nm -arch "$a" "$webp_symbol_file" 2>/dev/null || true)"
        else
            syms="$(nm -arch "$a" "$exe" 2>/dev/null || true)"   # captured first: `nm | grep -q` under pipefail fails on SIGPIPE
        fi
        case "$syms" in
            *" _WebPEncode"$'\n'*|*" _WebPEncode") ok "libwebp encoder present ($a)${webp_note}" ;;
            *) bad "libwebp (WebPEncode) not found for the $a slice${webp_note}" ;;
        esac
    done
    # Custom Core Image kernels: every Sources/Rendering/Shaders/*.cikernel must be a bundle resource.
    local k missing=0 total=0
    for k in Sources/Rendering/Shaders/*.cikernel; do
        total=$((total+1)); [ -n "$(find "$app/Contents/Resources" -name "$(basename "$k")" -print -quit)" ] || { bad "kernel not bundled: $(basename "$k")"; missing=1; }
    done
    [ "$missing" = 0 ] && ok "all $total .cikernel resources bundled"
    [ "$(pb LSMinimumSystemVersion)" = "14.0" ] && ok "LSMinimumSystemVersion 14.0" || bad "LSMinimumSystemVersion is not 14.0"

    local info; info="$(codesign -dv --entitlements - "$app" 2>&1 || true)"
    echo "$info" | grep -q "flags=.*runtime" && ok "hardened runtime enabled" || bad "hardened runtime flag missing"
    echo "$info" | grep -q "com.apple.security.app-sandbox" && ok "app sandbox entitlement" || bad "sandbox entitlement missing"
    echo "$info" | grep -q "com.apple.security.files.user-selected.read-write" && ok "user-selected read-write entitlement" || bad "file access entitlement missing"
    echo "$info" | grep -q "com.apple.security.device.usb" && ok "USB entitlement (camera tethering; a labelled GUESS, never tested with a camera)" || bad "USB entitlement missing (project.yml says it stays)"
    if echo "$info" | grep -q "get-task-allow"; then
        if [ "$strict_debug" = "yes" ]; then bad "debug entitlement get-task-allow present (notarization will reject it)"
        else echo "   note  get-task-allow present: normal for this local ad-hoc build; the Developer ID export must NOT have it (the full run checks)"; fi
    else ok "no get-task-allow"; fi
    if [ "$strict_debug" = "yes" ]; then
        local detail; detail="$(codesign -dvv "$app" 2>&1 || true)"
        echo "$detail" | grep -q "Authority=Developer ID Application" && ok "signed with a Developer ID Application certificate" || bad "not signed with Developer ID Application"
        echo "$detail" | grep -q "^Timestamp=" && ok "secure timestamp present" || bad "no secure timestamp (notarization requires one)"
    fi
    echo "   size  $(du -sh "$app" | cut -f1)"
}

# Extended attributes (e.g. com.apple.TextEncoding on the compiled model's metadata.json) are packed by `ditto -c -k` as AppleDouble `._*`
# entries; a plain `unzip`/third-party extractor turns them into real files INSIDE the sealed bundle and `codesign --verify` then fails.
# The seal covers file contents, not xattrs, so stripping them keeps a valid signature valid. Zip with --noextattr --norsrc as well.
strip_xattrs() { xattr -cr "$1"; }
zip_app() { ditto -c -k --keepParent --noextattr --norsrc "$1" "$2"; }

# Final gate: extract the zip with PLAIN unzip (what a non-Finder user gets) and require a clean seal and no AppleDouble entries.
# The listing is captured first (`unzip -l | grep -q` under pipefail dies of SIGPIPE and the check could never fail); a failed listing is a failure.
verify_zip() {
    local zip="$1" tmp app listing hits
    say "Zip check (plain unzip): $zip"
    if ! listing="$(unzip -l "$zip" 2>&1)"; then bad "unzip -l failed on $zip"; return 0; fi
    hits="$(grep -E '(^|[[:space:]/])\._|__MACOSX' <<<"$listing" || true)"
    if [ -n "$hits" ]; then bad "zip contains AppleDouble (._*) entries"; head -5 <<<"$hits"; else ok "no ._ entries in the zip"; fi
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' RETURN
    if ! unzip -q "$zip" -d "$tmp"; then bad "plain unzip failed on $zip"; return 0; fi
    app="$(find "$tmp" -maxdepth 1 -name '*.app' -print -quit)"
    if [ -n "$app" ] && codesign --verify --deep --strict "$app" 2>/dev/null; then
        ok "plain-unzip extract passes codesign --verify --deep --strict"
    else
        bad "plain-unzip extract FAILS codesign --verify --deep --strict"
        if [ -n "$app" ]; then codesign --verify --deep --strict --verbose=2 "$app" 2>&1 | head -5 || true; fi
    fi
    return 0
}

# scripts/release.sh --selftest-zip: proves verify_zip fails on bad zips and passes on a clean one (no build, no Apple account).
selftest_zip() {
    local d fails=0 r
    d="$(mktemp -d)"
    trap 'rm -rf "$d"' RETURN
    mkdir -p "$d/Fake.app/Contents/MacOS" "$d/Fake.app/Contents/Resources"
    printf '#!/bin/sh\n' > "$d/Fake.app/Contents/MacOS/Fake"; chmod +x "$d/Fake.app/Contents/MacOS/Fake"
    printf '{}' > "$d/Fake.app/Contents/Resources/metadata.json"
    printf '<?xml version="1.0"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleExecutable</key><string>Fake</string><key>CFBundleIdentifier</key><string>test.fake</string></dict></plist>' > "$d/Fake.app/Contents/Info.plist"
    codesign --force --sign - "$d/Fake.app" 2>/dev/null
    cp -R "$d/Fake.app" "$d/Dirty.app"
    xattr -w com.apple.TextEncoding "utf-8;134217984" "$d/Dirty.app/Contents/Resources/metadata.json"
    ditto -c -k --keepParent "$d/Dirty.app" "$d/xattr.zip"                          # the 1.6.0 shape: AppleDouble inside the bundle
    mkdir "$d/top"; cp -R "$d/Fake.app" "$d/top/"; : > "$d/top/._Fake.app"
    ( cd "$d/top" && zip -qr "$d/toplevel.zip" Fake.app ._Fake.app )                # AppleDouble outside the bundle
    cp -R "$d/Fake.app" "$d/Clean.app"; strip_xattrs "$d/Clean.app"
    zip_app "$d/Clean.app" "$d/clean.zip"
    for z in xattr toplevel; do
        FAILED=0; verify_zip "$d/$z.zip" >"$d/$z.out" 2>&1; r=$FAILED
        cat "$d/$z.out"; [ "$r" = 1 ] && echo "   selftest ok: $z.zip is rejected" || { echo "   SELFTEST FAIL: $z.zip was accepted"; fails=1; }
    done
    FAILED=0; verify_zip "$d/clean.zip"; r=$FAILED
    [ "$r" = 0 ] && echo "   selftest ok: clean.zip is accepted" || { echo "   SELFTEST FAIL: clean.zip was rejected"; fails=1; }
    FAILED=0; verify_zip "$d/missing.zip"; r=$FAILED
    [ "$r" = 1 ] && echo "   selftest ok: an unreadable zip is rejected" || { echo "   SELFTEST FAIL: unreadable zip accepted"; fails=1; }
    return $fails
}
if [ "${1:-}" = "--selftest-zip" ]; then selftest_zip && { say "SELFTEST PASSED"; exit 0; } || { say "SELFTEST FAILED"; exit 1; }; fi

say "Generating the Xcode project"
xcodegen generate >/dev/null

if [ "$MODE" = "check" ] || [ "$MODE" = "unsigned" ]; then
    say "Building Release (universal arm64 + x86_64, ad-hoc signed; no Apple account needed)"
    APP="build/check/Build/Products/Release/PhotoApp.app"
    rm -rf "$APP" # a failed build must not be able to pass by checking an app left over from an earlier run
    xcodebuild -scheme PhotoApp -configuration Release -derivedDataPath build/check "${ARCH_ARGS[@]}" build 2>&1 | grep -E "error:|BUILD (SUCCEEDED|FAILED)" || true
    [ -d "$APP" ] || { echo "Release build failed" >&2; exit 1; }
    verify_bundle "$APP"
    say "Signing"
    SIG="$(codesign -dv "$APP" 2>&1 | grep -E "^Signature" || true)"
    echo "   $SIG   (expected 'adhoc' here; the full run signs with Developer ID)"
    [ "$FAILED" = 0 ] || { say "PREFLIGHT FOUND PROBLEMS (above)"; exit 1; }
    say "PREFLIGHT PASSED"
    if [ "$MODE" = "unsigned" ]; then
        NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$APP/Contents/Info.plist")"
        VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
        UOUT="build/unsigned"
        rm -rf "$UOUT"; mkdir -p "$UOUT/stage"
        ditto "$APP" "$UOUT/stage/$NAME.app"         # the bundle folder name is not part of the signature, so renaming the copy is safe
        strip_xattrs "$UOUT/stage/$NAME.app"
        codesign --verify --deep --strict "$UOUT/stage/$NAME.app" || { echo "signature broke after stripping xattrs" >&2; exit 1; }
        zip_app "$UOUT/stage/$NAME.app" "$UOUT/$NAME-$VERSION-unsigned.zip"
        rm -rf "$UOUT/stage"
        verify_zip "$UOUT/$NAME-$VERSION-unsigned.zip"
        [ "$FAILED" = 0 ] || { echo "the zip failed its check (above); do not publish it" >&2; exit 1; }
        say "DONE: $UOUT/$NAME-$VERSION-unsigned.zip (NOT notarized — see docs/RELEASE.md, 'Without a paid Apple account')"
    fi
    exit 0
fi

# --- full release ------------------------------------------------------------------------------------------------------------------------
: "${TEAM_ID:?set TEAM_ID to your 10-character Apple team id (see docs/RELEASE.md)}"
security find-identity -v -p codesigning | grep -q "$SIGN_IDENTITY" || { echo "no '$SIGN_IDENTITY' certificate in the keychain (see docs/RELEASE.md)" >&2; exit 2; }
xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 || { echo "notarytool profile '$NOTARY_PROFILE' not found (see docs/RELEASE.md)" >&2; exit 2; }

rm -rf "$OUT"; mkdir -p "$OUT"
say "Archiving (Developer ID, hardened runtime, secure timestamp)"
xcodebuild -scheme PhotoApp -configuration Release -archivePath "$OUT/PhotoApp.xcarchive" archive "${ARCH_ARGS[@]}" \
    DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$SIGN_IDENTITY" OTHER_CODE_SIGN_FLAGS="--timestamp" \
    2>&1 | grep -E "error:|ARCHIVE (SUCCEEDED|FAILED)"

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>teamID</key><string>$TEAM_ID</string>
  <key>signingStyle</key><string>manual</string>
  <key>signingCertificate</key><string>$SIGN_IDENTITY</string>
</dict></plist>
PLIST
say "Exporting"
xcodebuild -exportArchive -archivePath "$OUT/PhotoApp.xcarchive" -exportOptionsPlist "$OUT/ExportOptions.plist" -exportPath "$OUT/export" 2>&1 | grep -E "error:|EXPORT (SUCCEEDED|FAILED)"
APP="$OUT/export/PhotoApp.app"
verify_bundle "$APP" yes "$OUT/PhotoApp.xcarchive/dSYMs/PhotoApp.app.dSYM/Contents/Resources/DWARF/PhotoApp"
[ "$FAILED" = 0 ] || { echo "fix the problems above before notarizing" >&2; exit 1; }
codesign --verify --deep --strict --verbose=2 "$APP"

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP/Contents/Info.plist")"
NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleDisplayName' "$APP/Contents/Info.plist")"
ZIP="$OUT/$NAME-$VERSION.zip"
say "Notarizing (this waits for Apple, usually a few minutes)"
strip_xattrs "$APP"                                    # before the upload; the Developer ID seal covers contents, not xattrs
codesign --verify --deep --strict "$APP"
zip_app "$APP" "$OUT/notarize-upload.zip"
NOTARY_OUT="$(xcrun notarytool submit "$OUT/notarize-upload.zip" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1)" || true
echo "$NOTARY_OUT"
# `--wait` can exit 0 even for an Invalid result: require the explicit verdict.
if ! echo "$NOTARY_OUT" | grep -qE "^ *status: Accepted"; then
    SUB_ID="$(echo "$NOTARY_OUT" | awk '/^ *id:/ {print $2; exit}')"
    echo "Notarization was NOT accepted. Details: xcrun notarytool log ${SUB_ID:-<submission-id>} --keychain-profile $NOTARY_PROFILE" >&2
    exit 1
fi
say "Stapling"
xcrun stapler staple "$APP"
xcrun stapler validate "$APP"
spctl -a -t exec -vv "$APP"
FINAL="$OUT/$NAME.app"
ditto "$APP" "$FINAL"                                  # ship it under the product name (the stapled ticket and signature are unaffected)
strip_xattrs "$FINAL"                                  # last byte-level change; Gatekeeper is re-checked on the final bytes below
xcrun stapler validate "$FINAL"
spctl -a -t exec -vv "$FINAL"
zip_app "$FINAL" "$ZIP"
rm -f "$OUT/notarize-upload.zip"
verify_zip "$ZIP"
[ "$FAILED" = 0 ] || { echo "the zip failed its check (above); do not publish it" >&2; exit 1; }
say "DONE: $ZIP"
echo "Next: test it on a Mac that has never run the app (docs/RELEASE.md, 'Clean-machine test')."

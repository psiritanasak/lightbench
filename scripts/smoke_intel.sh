#!/bin/bash
# Smoke test of the x86_64 slice of a built Lightbench.app under Rosetta 2,
# run on an Apple silicon Mac. See docs/RELEASE.md ("Intel smoke test").
#
# Usage: scripts/smoke_intel.sh [--wait N] [--check-catalog] <Lightbench.app | release.zip>
#
# Never touches the original app or the real sandbox container: it works on a
# throwaway copy under a throwaway bundle id, and cleans up on exit.
# No screen capture, clicks or keystrokes (no automation permissions needed).
set -u

WAIT=15
CHECK_CATALOG=0
INPUT=""
while [ $# -gt 0 ]; do
  case "$1" in
    --wait) WAIT="${2:-}"; shift 2 ;;
    --check-catalog) CHECK_CATALOG=1; shift ;;
    -h|--help) sed -n 2,9p "$0"; exit 0 ;;
    -*) echo "Unknown option: $1" >&2; exit 2 ;;
    *) INPUT="$1"; shift ;;
  esac
done
case "$WAIT" in ''|*[!0-9]*) echo "--wait needs a whole number of seconds" >&2; exit 2 ;; esac
[ -n "$INPUT" ] || { echo "Usage: $0 [--wait N] [--check-catalog] <app-or-zip>" >&2; exit 2; }

REAL_ID="com.photoapp.PhotoApp"
WORK=""
PID=""
THROWAWAY_ID=""
RESULT=1

cleanup() {
  # Kill ONLY the pid this script found; never by name.
  if [ -n "$PID" ] && kill -0 "$PID" 2>/dev/null; then
    kill "$PID" 2>/dev/null
    for _ in 1 2 3 4 5 6 7 8 9 10; do kill -0 "$PID" 2>/dev/null || break; sleep 0.5; done
    kill -0 "$PID" 2>/dev/null && kill -9 "$PID" 2>/dev/null
  fi
  # Only ever delete things named after the throwaway id, and never the real id.
  if [ -n "$THROWAWAY_ID" ] && [ "$THROWAWAY_ID" != "$REAL_ID" ] && [[ "$THROWAWAY_ID" == ${REAL_ID}.intelcheck* ]]; then
    rm -rf "$HOME/Library/Containers/$THROWAWAY_ID" \
           "$HOME/Library/Preferences/$THROWAWAY_ID.plist" \
           "$HOME/Library/Saved Application State/$THROWAWAY_ID.savedState" 2>/dev/null
  fi
  [ -n "$WORK" ] && [ -d "$WORK" ] && rm -rf "$WORK"
  exit "$RESULT"
}
trap cleanup EXIT
trap 'RESULT=1; exit 1' INT TERM

refuse() { echo "SKIPPED (cannot run here): $1" >&2; RESULT=2; exit 2; }
fail()   { echo "FAIL: $1"; FAILED=1; }
pass()   { echo "ok:   $1"; }

# --- (1) preconditions ------------------------------------------------------
[ "$(uname -m)" = "arm64" ] || refuse "this host is not Apple silicon (arm64); the check runs the x86_64 slice under Rosetta 2."
arch -x86_64 /usr/bin/true 2>/dev/null || refuse "Rosetta 2 is not installed (try: softwareupdate --install-rosetta --agree-to-license)."
[ -e "$INPUT" ] || refuse "no such file or folder: $INPUT"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/smoke_intel.XXXXXX")" || refuse "cannot create a temp dir"
WORK="$(cd -P "$WORK" && pwd)"  # resolved spelling (/private/var), as ps reports it
SRC_APP=""
if [ -d "$INPUT" ] && [[ "$INPUT" == *.app || "$INPUT" == *.app/ ]]; then
  SRC_APP="${INPUT%/}"
elif [ -f "$INPUT" ] && [[ "$INPUT" == *.zip ]]; then
  mkdir "$WORK/extract"
  ditto -x -k "$INPUT" "$WORK/extract" || refuse "could not extract $INPUT"
  SRC_APP="$(find "$WORK/extract" -maxdepth 2 -name '*.app' -type d | head -1)"
  [ -n "$SRC_APP" ] || refuse "no .app inside $INPUT"
else
  refuse "expected a .app folder or a .zip: $INPUT"
fi
[ -f "$SRC_APP/Contents/Info.plist" ] || refuse "not an app bundle (no Contents/Info.plist): $SRC_APP"

PB=/usr/libexec/PlistBuddy
EXE_NAME="$($PB -c 'Print :CFBundleExecutable' "$SRC_APP/Contents/Info.plist" 2>/dev/null)"
[ -n "$EXE_NAME" ] && [ -f "$SRC_APP/Contents/MacOS/$EXE_NAME" ] || refuse "executable not found in the bundle"
ARCHS="$(lipo -archs "$SRC_APP/Contents/MacOS/$EXE_NAME" 2>/dev/null)"
case " $ARCHS " in *" x86_64 "*) ;; *) refuse "the binary has no x86_64 slice (archs: ${ARCHS:-unknown})." ;; esac
echo "Input: $INPUT (archs: $ARCHS)"

# --- (2) throwaway copy -----------------------------------------------------
COPY="$WORK/copy/$(basename "$SRC_APP")"
mkdir "$WORK/copy"
ditto "$SRC_APP" "$COPY" || refuse "could not copy the app"
THROWAWAY_ID="$REAL_ID.intelcheck$(date +%s)"
[ "$THROWAWAY_ID" != "$REAL_ID" ] || refuse "internal error: throwaway id equals the real id"
ORIG_ID="$($PB -c 'Print :CFBundleIdentifier' "$COPY/Contents/Info.plist")"
[ "$ORIG_ID" != "$THROWAWAY_ID" ] || refuse "internal error: id unchanged"
[ ! -e "$HOME/Library/Containers/$THROWAWAY_ID" ] || refuse "throwaway container already exists"

$PB -c "Set :CFBundleIdentifier $THROWAWAY_ID" "$COPY/Contents/Info.plist" || refuse "cannot set the bundle id"
$PB -c "Delete :LSArchitecturePriority" "$COPY/Contents/Info.plist" >/dev/null 2>&1
$PB -c "Add :LSArchitecturePriority array" -c "Add :LSArchitecturePriority:0 string x86_64" "$COPY/Contents/Info.plist" || refuse "cannot set LSArchitecturePriority"

codesign -d --entitlements :- "$SRC_APP" > "$WORK/entitlements.plist" 2>/dev/null
if [ -s "$WORK/entitlements.plist" ]; then
  codesign --force --deep --sign - --entitlements "$WORK/entitlements.plist" "$COPY" >/dev/null 2>&1 || refuse "ad hoc re-sign failed"
else
  refuse "could not read the original entitlements"
fi
echo "Throwaway copy: $COPY (bundle id $THROWAWAY_ID)"

# --- (3) launch and check ---------------------------------------------------
FAILED=0
DIAG="$HOME/Library/Logs/DiagnosticReports"
touch "$WORK/start_marker"
open -n "$COPY" || refuse "open -n failed"

for _ in $(seq 1 "$WAIT"); do
  PID="$(pgrep -f "$COPY/Contents/MacOS/" | head -1)"
  [ -n "$PID" ] && break
  sleep 1
done
if [ -z "$PID" ]; then
  fail "no process appeared within ${WAIT}s"
else
  # Let it run for the remainder of the wait window, then check it is still alive.
  sleep "$WAIT"
  if kill -0 "$PID" 2>/dev/null; then pass "process $PID still alive after ${WAIT}s"; else fail "process $PID exited within ${WAIT}s"; fi
  VM="$(vmmap "$PID" 2>/dev/null | grep -m1 'Code Type:')"
  case "$VM" in
    *"X86-64 (translated)"*) pass "vmmap: ${VM}" ;;
    *) fail "vmmap did not report X86-64 (translated): '${VM:-no output}'" ;;
  esac
fi

NEWCRASH="$(find "$DIAG" -maxdepth 1 -name "${EXE_NAME}*.ips" -newer "$WORK/start_marker" 2>/dev/null)"
if [ -n "$NEWCRASH" ]; then fail "new crash report(s): $NEWCRASH"; else pass "no new crash report for $EXE_NAME"; fi

if [ "$CHECK_CATALOG" = 1 ]; then
  FOUND=""
  for _ in 1 2 3 4 5; do
    FOUND="$(find "$HOME/Library/Containers/$THROWAWAY_ID/Data/Library/Application Support" -name catalog.sqlite 2>/dev/null | head -1)"
    [ -n "$FOUND" ] && break
    sleep 1
  done
  if [ -n "$FOUND" ]; then pass "catalog.sqlite created in the throwaway container"; else fail "no catalog.sqlite in the throwaway container"; fi
fi

if [ "$FAILED" = 0 ]; then
  echo "PASS: x86_64 slice launched under Rosetta 2 and stayed up (host check only; see docs/RELEASE.md for what this does not prove)"
  RESULT=0
else
  echo "FAIL: see the lines above"
  RESULT=1
fi
exit "$RESULT"

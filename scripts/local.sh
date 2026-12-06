#!/bin/bash
# Builds and tests Disk Alert on this Mac, the way CI does, without touching GitHub.
#   ./scripts/local.sh           build, then run every test
#   ./scripts/local.sh build     build only
#   ./scripts/local.sh test      test the last build
# Prints where the app and its installer are. Your own Disk Alert settings, drive list, history
# and running agent are backed up before the tests and put back after (see scripts/test.sh).
set -uo pipefail
cd "$(dirname "$0")/.."
REPO="$PWD"

# A project on an exFAT or FAT drive can't hold an app bundle: macOS stores file details in ._
# files next to each file, which breaks the app's signature. Build on the Mac's own disk instead.
probe="$REPO/.da-fs-probe"
touch "$probe" && xattr -w app.diskalert.probe 1 "$probe" 2>/dev/null
if [ -e "$REPO/._.da-fs-probe" ]; then
  export DISK_ALERT_BUILD="${DISK_ALERT_BUILD:-$HOME/Library/Caches/Disk Alert Build}"
fi
rm -f "$probe" "$REPO/._.da-fs-probe"
BUILD="${DISK_ALERT_BUILD:-build}"

what="${1:-all}"
if [ "$what" = all ] || [ "$what" = build ]; then
  ./scripts/build.sh || exit 1
fi

if [ "$what" = all ] || [ "$what" = test ]; then
  # Run the tests outside whatever started this script (Terminal, an editor, Claude). Otherwise
  # the test programs that use the drive count as part of that app and the lists come out wrong.
  # The tests run as an orphan, adopted by launchd, the same as programs on a fresh Mac.
  LOG="$(mktemp -t disk-alert-test)"; STATUS="$LOG.status"; rm -f "$STATUS"
  ( ( DISK_ALERT_BUILD="$BUILD" ./scripts/test.sh > "$LOG" 2>&1; echo $? > "$STATUS" ) & )
  tail -n +1 -f "$LOG" & TAIL=$!
  while [ ! -s "$STATUS" ]; do sleep 1; done
  sleep 0.5; kill "$TAIL" 2>/dev/null
  result=$(cat "$STATUS"); rm -f "$LOG" "$STATUS"
  echo
  echo "App: $BUILD/Disk Alert.app"
  [ "$result" = 0 ] || exit "$result"
fi
find "$REPO" -name '._*' -not -path '*/.git/*' -delete 2>/dev/null
find "$REPO/.git" -name '._*' -delete 2>/dev/null
exit 0

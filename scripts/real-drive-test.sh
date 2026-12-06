#!/bin/bash
# Tries Disk Alert's newest build on a real, plugged-in drive you don't mind ejecting:
#   ./scripts/real-drive-test.sh /Volumes/<spare drive>
# 1. Keep awake: macOS reports Disk Alert holding the Mac awake for it.
# 2. How long macOS takes to refuse ejecting it while a program uses it.
# 3. Last, a real scheduled eject with two apps using it: they quit and the drive ejects.
#    Afterwards the drive is ejected; unplug it and plug it back in to use it again.
# Only writes inside a "Disk Alert Test" folder on the drive, which stays there afterwards.
set -uo pipefail
cd "$(dirname "$0")/.."
VOL="${1:-}"
BUILD="${DISK_ALERT_BUILD:-build}"
[ -d "$BUILD/Disk Alert.app" ] || BUILD="$HOME/Library/Caches/Disk Alert Build"
AGENT="$BUILD/Disk Alert.app/Contents/Library/LoginItems/Disk Alert Agent.app/Contents/MacOS/DiskAlertAgent"

[ -n "$VOL" ] && [ -d "$VOL" ] || { echo "Usage: $0 /Volumes/<spare drive>"; exit 2; }
case "$VOL" in /Volumes/*) ;; *) echo "Not a drive under /Volumes: $VOL"; exit 2;; esac
if [ "$(df "$PWD" | tail -1 | awk '{print $1}')" = "$(df "$VOL" | tail -1 | awk '{print $1}')" ]; then
  echo "Refusing: this project is on $VOL."; exit 2
fi
DISK=$(diskutil info "$VOL" | awk -F': *' '/Part of Whole/{print $2}')
diskutil info "$VOL" | grep -q "Internal: *No\|Device Location: *External\|Removable Media: *Removable" || { echo "Refusing: $VOL isn't an external drive."; exit 2; }
[ -x "$AGENT" ] || { echo "Build first: ./scripts/local.sh build"; exit 2; }

WORK=$(mktemp -d); SUPPORT="$HOME/Library/Application Support/Disk Alert"
cp -Rp "$SUPPORT" "$WORK/support" 2>/dev/null
FAILED=0; pass() { echo "PASS  $1"; }; fail() { echo "FAIL  $1"; FAILED=1; }
cleanup() { pkill -f "$WORK/" 2>/dev/null; rm -rf "$VOL/Disk Alert Test" 2>/dev/null
  rm -rf "$SUPPORT"; cp -Rp "$WORK/support" "$SUPPORT" 2>/dev/null; rm -rf "$WORK"; }
trap cleanup EXIT
NAME=$(basename "$VOL"); T="$VOL/Disk Alert Test"; mkdir -p "$T"
echo "Drive: $NAME ($DISK)"

echo "== Keep awake"
echo '{"keepAwake": true}' > "$SUPPORT/settings.json"
"$AGENT" > "$WORK/agent.log" 2>&1 & A=$!; sleep 5
line=$(pmset -g assertions | grep "pid $A(" | grep "Disk Alert: keeping")
echo "  macOS reports: $(echo "$line" | sed 's/^ *//')"
echo "$line" | grep -q "$NAME" && pass "keeps the Mac awake while $NAME is connected" || fail "keeps the Mac awake while $NAME is connected"
kill $A 2>/dev/null; sleep 1
[ -z "$(pmset -g assertions | grep "pid $A(")" ] && pass "and lets go when Disk Alert stops" || fail "and lets go when Disk Alert stops"

echo "== Ejecting while a program uses it"
( ( cd "$T" && exec sleep 60 ) & ); sleep 1
start=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
out=$(diskutil eject "$DISK" 2>&1); st=$?
took=$(perl -MTime::HiRes=time -e "printf '%.2f', time - $start")
echo "  macOS said no after $took s: $(echo "$out" | head -2 | tr '\n' ' ')"
[ $st != 0 ] && [ -d "$VOL" ] && pass "a drive in use stays put" || fail "a drive in use stays put"
pkill -f "sleep 60"; sleep 1

echo "== Scheduled eject, for real, with two apps using it"
xcrun swiftc -O Tests/Holder.swift -o "$WORK/holder" 2>/dev/null
for n in One Two; do a="$WORK/DA Holder $n.app"; mkdir -p "$a/Contents/MacOS"; cp "$WORK/holder" "$a/Contents/MacOS/holder"
  printf '<?xml version="1.0"?><plist version="1.0"><dict><key>CFBundleName</key><string>DA Holder %s</string><key>CFBundleIdentifier</key><string>app.diskalert.test.%s</string><key>CFBundleExecutable</key><string>holder</string><key>CFBundlePackageType</key><string>APPL</string><key>LSUIElement</key><true/></dict></plist>' $n $n > "$a/Contents/Info.plist"
  codesign -f -s - "$a" 2>/dev/null; done
open -n -g "$WORK/DA Holder One.app" --args "$T/one.txt" --helper 2
open -n -g "$WORK/DA Holder Two.app" --args "$T/two.txt" --open-after 3
for _ in $(seq 50); do [ -s "$T/one.txt.pid" ] && break; sleep 0.2; done
sleep 4; rm -f "$T"/*.pid
start=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
r=$(perl -e 'alarm 150; exec @ARGV' "$AGENT" --eject-now "$VOL" 2> "$WORK/night.log" | sed -n 's/^Result: //p')
took=$(perl -MTime::HiRes=time -e "printf '%.1f', time - $start - 4")
echo "  result after $took s: $r"
grep '^Notification:' "$WORK/night.log" | sed 's/^/  /'
echo "$r" | grep -q "^ejected | quit: DA Holder One, DA Holder Two" && [ ! -d "$VOL" ] \
  && pass "both apps quit and $NAME ejected" || fail "both apps quit and $NAME ejected"
diskutil list "$DISK" >/dev/null 2>&1 && echo "  ($DISK is still attached: diskutil mountDisk $DISK brings it back)" \
  || echo "  ($NAME is fully ejected: unplug it and plug it back in to use it again)"
echo; [ $FAILED = 0 ] && echo "All real-drive tests passed." || echo "Some real-drive tests failed."
exit $FAILED

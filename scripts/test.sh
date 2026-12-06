#!/bin/bash
# Tests Disk Alert after ./scripts/build.sh. Needs macOS.
#  1. Unit tests (Tests/main.swift): holding alerts while the Mac is asleep or locked, release notes.
#  2. Runs the built agent against real disk images and checks what it records.
#  3. A busy drive: what's using it, Try Again, and Force Eject (which the agent must count as an eject).
set -uo pipefail
cd "$(dirname "$0")/.."

BUILD="${DISK_ALERT_BUILD:-build}"   # where scripts/build.sh put the app
AGENT="$BUILD/Disk Alert.app/Contents/Library/LoginItems/Disk Alert Agent.app/Contents/MacOS/DiskAlertAgent"
SUPPORT="$HOME/Library/Application Support/Disk Alert"
WORK="$(mktemp -d)"
FAILED=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; FAILED=1; }

# The tests write to the real support folder and stop the real agent. Everything of yours is put
# back when they finish, even if they fail or are interrupted: your settings, drive list and
# history, Disk Alert's preferences, and the installed agent (restarted as it was).
REAL_PLIST="$HOME/Library/LaunchAgents/app.diskalert.agent.plist"
[ -d "$SUPPORT" ] && cp -Rp "$SUPPORT" "$WORK/support-backup"
[ -f "$REAL_PLIST" ] && cp -p "$REAL_PLIST" "$WORK/agent-backup.plist"
defaults export app.diskalert "$WORK/defaults-backup.plist" 2>/dev/null
launchctl bootout "gui/$(id -u)/app.diskalert.agent" 2>/dev/null
restore_everything() {
  pkill -f "$WORK/" 2>/dev/null
  rm -rf "$SUPPORT"
  [ -d "$WORK/support-backup" ] && cp -Rp "$WORK/support-backup" "$SUPPORT"
  [ -f "$WORK/defaults-backup.plist" ] && defaults import app.diskalert "$WORK/defaults-backup.plist"
  launchctl bootout "gui/$(id -u)/app.diskalert.agent" 2>/dev/null
  if [ -f "$WORK/agent-backup.plist" ]; then
    cp -p "$WORK/agent-backup.plist" "$REAL_PLIST"
    launchctl bootstrap "gui/$(id -u)" "$REAL_PLIST" 2>/dev/null
  fi
  rm -rf "$WORK"
}
trap restore_everything EXIT

echo "== Unit tests"
if xcrun swiftc Sources/Shared/AlertHold.swift Sources/Shared/ReleaseNotes.swift Sources/Shared/Overnight.swift Tests/main.swift -o "$WORK/unit-tests"; then
  "$WORK/unit-tests" || FAILED=1
else
  fail "unit tests compile"
fi

echo
echo "== What this Mac reports (alerts are held while it is asleep, locked or its display is off)"
cat > "$WORK/presence.swift" <<'EOF'
import CoreGraphics
let info = (CGSessionCopyCurrentDictionary() as? [String: Any]) ?? [:]
print("screen locked: \(info["CGSSessionScreenIsLocked"] ?? "not reported")")
print("on console: \(info["kCGSSessionOnConsoleKey"] ?? "not reported")")
print("main display asleep: \(CGDisplayIsAsleep(CGMainDisplayID()) != 0)")
EOF
xcrun swift "$WORK/presence.swift" || echo "(couldn't read presence)"

echo
echo "== Agent with real disk images"
# Prints "kind name" for each history entry, oldest first.
history() {
  python3 -c 'import json,sys
for e in reversed(json.load(open(sys.argv[1]))): print(e["kind"], e["name"])' "$SUPPORT/history.json" 2>/dev/null
}
wait_for() { # wait_for "<kind> <name>"
  for _ in $(seq 1 40); do history | grep -qx "$1" && return 0; sleep 0.5; done
  return 1
}

rm -rf "$SUPPORT"
hdiutil create -quiet -size 20m -fs HFS+ -volname "DA Before" "$WORK/before.dmg"
hdiutil create -quiet -size 20m -fs HFS+ -volname "DA Test" "$WORK/test.dmg"
hdiutil attach -quiet -nobrowse "$WORK/before.dmg"

"$AGENT" > "$WORK/agent.log" 2>&1 &
AGENT_PID=$!
sleep 6   # Drives already attached are noted silently for the agent's first 3 seconds.

hdiutil attach -quiet -nobrowse "$WORK/test.dmg"
if wait_for "connected DA Test"; then pass "attaching a disk image logs \"connected\""
else fail "attaching a disk image logs \"connected\" (held or missed)"; fi

hdiutil detach -quiet "/Volumes/DA Test"
if wait_for "ejected DA Test"; then pass "ejecting it logs \"ejected\""
else fail "ejecting it logs \"ejected\""; fi

if history | grep -q "DA Before"; then fail "a disk already attached at startup stays silent"
else pass "a disk already attached at startup stays silent"; fi

if python3 -c 'import json,sys; sys.exit(any(d["name"].startswith("DA ") for d in json.load(open(sys.argv[1])).values()))' \
     "$SUPPORT/drives.json" 2>/dev/null || [ ! -f "$SUPPORT/drives.json" ]; then
  pass "disk images stay out of the drive list"
else
  fail "disk images stay out of the drive list"
fi

if kill -0 "$AGENT_PID" 2>/dev/null; then pass "agent still running"; else fail "agent still running"; fi
grep "^Notification:" "$WORK/agent.log" | sed 's/^/  /'
if grep -qE '^Notification: Drive Connected \| DA Test \| .*free of .* · Mac OS Extended · [0-9]{1,2}:[0-9]{2}[^·]*$' "$WORK/agent.log"; then pass "the connected alert reads free space, then format, then the time, last"
else fail "the connected alert reads free space, then format, then the time, last"; fi
if grep -qE '^Notification: .* \| DA Test \| Disk image closed · [0-9]{1,2}:[0-9]{2}[^·]*$' "$WORK/agent.log"; then pass "the ejected alert ends with the time too"
else fail "the ejected alert ends with the time too"; fi

echo
echo "== A busy drive"
# The same code the app uses: NSWorkspace to eject, DriveUsers to list what's using the drive,
# ForceEject for Force Eject.
cat > "$WORK/main.swift" <<'SWIFT'
import AppKit
let mode = CommandLine.arguments[1], path = CommandLine.arguments[2]
let started = Date()
// How long each step takes, to stderr so the results on stdout stay as they are.
defer { FileHandle.standardError.write(Data(String(format: "    (%@ took %.2f s)\n", mode, Date().timeIntervalSince(started)).utf8)) }
switch mode {
case "eject":
    do { try NSWorkspace.shared.unmountAndEjectDevice(at: URL(fileURLWithPath: path)); print("ejected") }
    catch { print(VolumeInfo.isMounted(path) ? "busy" : "gone") }
case "scan":
    for u in DriveUsers.scan(mountPoint: path) { print("\(u.kind)|\(u.name)|\(u.detail)") }
case "dissent":
    for u in DriveUsers.dissenters(inEjectError: path) { print("\(u.kind)|\(u.name)|\(u.detail)") }
case "notify-settings":
    // What the app does after a settings change: tells the agent.
    DistributedNotificationCenter.default().postNotificationName(AppSettings.changedNotice, object: nil, userInfo: nil, deliverImmediately: true)
    Thread.sleep(forTimeInterval: 0.5)
case "eject-disk":
    // What the eject window does: diskutil, by device name.
    let r = DriveUsers.run("/usr/sbin/diskutil", ["eject", VolumeInfo.wholeDisk(atMountPoint: path) ?? path])
    print(r.status == 0 ? "ejected" : (VolumeInfo.isMounted(path) ? "busy" : "gone"))
case "force":
    let disk = VolumeInfo.wholeDisk(atMountPoint: path)
    let why = ForceEject.run(mountPoint: path)
    print(why == nil && !VolumeInfo.isMounted(path) ? "forced" : "failed: \(why ?? "still mounted")")
    FileHandle.standardError.write(Data(String(format: "    (unmounted after %.2f s; the window closes here)\n", Date().timeIntervalSince(started)).utf8))
    // The app lets the drive finish ejecting in the background. This helper waits for that, so the
    // disk image is fully detached before the next test attaches it again.
    if let disk {
        for _ in 0..<100 where FileManager.default.fileExists(atPath: "/dev/" + disk) { Thread.sleep(forTimeInterval: 0.1) }
    }
default:
    print("unknown mode")
}
SWIFT
BUSY="/Volumes/DA Busy"
hdiutil create -quiet -size 20m -fs HFS+ -volname "DA Busy" "$WORK/busy.dmg"
if xcrun swiftc -O Sources/Shared/*.swift "$WORK/main.swift" -o "$WORK/drive"; then
  hdiutil attach -quiet -nobrowse "$WORK/busy.dmg"
  # Another program works in a folder on the drive. Started first, so it can't inherit the file below.
  (cd "$BUSY" && exec sleep 120) & SLEEP_PID=$!
  exec 3>"$BUSY/open file.txt"                  # this script keeps a file open on the drive
  # A program that loads a photo straight into memory and closes the file, as Preview does.
  head -c 65536 /dev/urandom > "$BUSY/IMG_4021.HEIC"
  python3 -c 'import mmap,sys,time; f=open(sys.argv[1],"rb"); m=mmap.mmap(f.fileno(),0,prot=mmap.PROT_READ); f.close(); time.sleep(120)' "$BUSY/IMG_4021.HEIC" 3>&- & MAP_PID=$!
  sleep 1

  r=$("$WORK/drive" eject-disk "$BUSY"); echo "  eject while in use: $r"
  if [ "$r" = busy ]; then pass "a drive in use fails to eject and is still there"
  else fail "a drive in use fails to eject and is still there"; fi

  echo "  lsof reports:"; /usr/sbin/lsof -n -P -- "$BUSY" 2>&1 | sed 's/^/    /'
  scan=$("$WORK/drive" scan "$BUSY"); echo "$scan" | sed 's/^/  using it: /'
  if echo "$scan" | grep -q '|“open file.txt” is open$'; then pass "lists the program with a file open, and which file"
  else fail "lists the program with a file open, and which file"; fi
  if echo "$scan" | grep -q '^process|sleep|Working in a folder on this drive$'; then pass "lists a program working in a folder on the drive"
  else fail "lists a program working in a folder on the drive"; fi
  if echo "$scan" | grep -qi '^process|python[^|]*|“IMG_4021.HEIC” is open$'; then pass "a photo loaded into memory shows as that file, not \"running from this drive\""
  else fail "a photo loaded into memory shows as that file, not \"running from this drive\""; fi

  echo "  diskutil's reason (Try Again reads it for processes the scan can't see):"
  /usr/sbin/diskutil eject "$BUSY" 2>&1 | sed 's/^/    /'
  r=$("$WORK/drive" dissent "Volume DA Busy on disk9s1 failed to unmount: dissented by PID $$ (/bin/bash)")
  echo "  parsed: $r"
  if [ "$r" = "process|bash|Using this drive" ]; then pass "reads which process blocked the eject from macOS's error"
  else fail "reads which process blocked the eject from macOS's error"; fi

  echo "  Clicking the real eject window's buttons:"
  APP="$BUILD/Disk Alert.app/Contents/MacOS/DiskAlert"
  ui=$(UI_TEST_CAPTURE="$(cd "$BUILD" && pwd)/eject-window-real" perl -e 'alarm 60; exec @ARGV' "$APP" --ui-test-eject "$BUSY" 2>&1); ui_status=$?
  echo "$ui" | sed 's/^/    /'
  if [ "$ui_status" = 0 ] && ! echo "$ui" | grep -q '^FAIL'; then pass "the eject window's buttons respond to real clicks"
  else fail "the eject window's buttons respond to real clicks (exit $ui_status)"; fi

  r=$("$WORK/drive" force "$BUSY"); echo "  force eject: $r"
  if [ "$r" = forced ] && [ ! -d "$BUSY" ]; then pass "Force Eject ejects a drive that's still in use"
  else fail "Force Eject ejects a drive that's still in use"; fi
  sleep 1
  if grep -q "Force eject: disk" "$WORK/agent.log"; then pass "the agent counts a Force Eject as an eject, not an unplug"
  else fail "the agent counts a Force Eject as an eject, not an unplug"; fi
  exec 3>&-; kill "$SLEEP_PID" "$MAP_PID" 2>/dev/null

  # Try Again: close what was using it, then eject works.
  hdiutil attach -quiet -nobrowse "$WORK/busy.dmg"
  exec 3>"$BUSY/open file.txt"
  r=$("$WORK/drive" eject "$BUSY"); echo "  eject with a file open: $r"
  exec 3>&-
  r2=$("$WORK/drive" eject "$BUSY"); echo "  after closing it: $r2"
  if [ "$r" = busy ] && [ "$r2" = ejected ]; then pass "Try Again after closing the file ejects it"
  else fail "Try Again after closing the file ejects it"; fi

  # The same in the real window, by clicking: Try Again while busy, then close what was using
  # the drive and Try Again once more. It must eject, close the window, and not crash.
  echo "  Clicking Try Again until it works:"
  hdiutil attach -quiet -nobrowse "$WORK/busy.dmg"
  (cd "$BUSY" && exec sleep 120) & H1=$!
  python3 -c 'import mmap,sys,time; f=open(sys.argv[1],"rb"); m=mmap.mmap(f.fileno(),0,prot=mmap.PROT_READ); f.close(); time.sleep(120)' "$BUSY/IMG_4021.HEIC" & H2=$!
  sleep 1
  ui=$(perl -e 'alarm 60; exec @ARGV' "$APP" --ui-test-eject "$BUSY" --release "$H1,$H2" 2>&1); ui_status=$?
  echo "$ui" | sed 's/^/    /'
  if [ "$ui_status" = 0 ] && ! echo "$ui" | grep -q '^FAIL'; then pass "Try Again ejects once the drive is free, without crashing"
  else fail "Try Again ejects once the drive is free, without crashing (exit $ui_status)"; fi
else
  fail "drive helper compiles"
fi

echo
echo "== Apps using a drive (stand-ins built just for this test)"
# Small apps that hold a file open on a drive, each under its own name, the way Preview or Pages would.
if xcrun swiftc -O Tests/Holder.swift -o "$WORK/holder" 2>/dev/null; then
  make_holder() { # make_holder <name> <id>
    local app="$WORK/$1.app"; mkdir -p "$app/Contents/MacOS"
    cp "$WORK/holder" "$app/Contents/MacOS/holder"
    cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>$1</string>
  <key>CFBundleIdentifier</key><string>app.diskalert.test.$2</string>
  <key>CFBundleExecutable</key><string>holder</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>LSUIElement</key><true/>
</dict></plist>
PLIST
    codesign --force --sign - --timestamp=none "$app" 2>/dev/null
  }
  make_holder "DA Holder One" one; make_holder "DA Holder Two" two; make_holder "DA Stubborn" stubborn
  hold() { # hold <app name> <file> [options]: starts it and waits until it has the file open
    local name="$1" file="$2"; shift 2
    rm -f "$file.pid"
    open -n -g "$WORK/$name.app" --args "$file" "$@"
    for _ in $(seq 1 50); do [ -s "$file.pid" ] && return 0; sleep 0.2; done
    return 1
  }
  running() { pgrep -f "$WORK/$1.app/" >/dev/null; }
  fresh_drive() { # fresh_drive <name>: a new disk image, attached
    hdiutil detach -quiet -force "/Volumes/$1" 2>/dev/null
    rm -f "$WORK/$1.dmg"
    hdiutil create -quiet -size 20m -fs HFS+ -volname "$1" "$WORK/$1.dmg" && hdiutil attach -quiet -nobrowse "$WORK/$1.dmg"
  }

  echo "  Quit Apps & Eject, one click, three things using the drive:"
  echo "  DA Holder One (with a helper that lingers 2 s after it quits), and DA Holder Two,"
  echo "  which only starts using the drive 2 s in, after the window has already listed what's using it."
  Q="/Volumes/DA Quit"; fresh_drive "DA Quit"
  hold "DA Holder One" "$Q/one.txt" --helper 2
  open -n -g "$WORK/DA Holder Two.app" --args "$Q/two.txt" --open-after 2
  sleep 0.5
  ui=$(UI_TEST_CAPTURE="$(cd "$BUILD" && pwd)/quit-window" perl -e 'alarm 90; exec @ARGV' "$APP" --ui-test-quit "$Q" 2>&1); ui_status=$?
  echo "$ui" | grep -v '^      (' | sed 's/^/    /'
  if [ "$ui_status" = 0 ] && ! echo "$ui" | grep -q '^FAIL'; then pass "one click on Quit Apps & Eject quits every app and ejects the drive"
  else fail "one click on Quit Apps & Eject quits every app and ejects the drive (exit $ui_status)"; fi
  if ! running "DA Holder One" && ! running "DA Holder Two"; then pass "both apps quit"
  else fail "both apps quit"; fi
  hdiutil detach -quiet -force "$Q" 2>/dev/null; pkill -f "$WORK/DA Holder" 2>/dev/null

  echo
  echo "== Scheduled eject"
  N="/Volumes/DA Night"
  night() { # night [agent options]: the scheduled eject, now, on DA Night. Prints the result line.
    DISKALERT_QUIT_GRACE="${GRACE:-20}" perl -e 'alarm 120; exec @ARGV' "$AGENT" --eject-now "$N" "$@" 2> "$WORK/night.log" | grep '^Result:' | sed 's/^Result: //'
  }
  fresh_drive "DA Night"
  hold "DA Holder One" "$N/one.txt" --helper 2; hold "DA Holder Two" "$N/two.txt"
  r=$(night); echo "  two apps using it: $r"
  if echo "$r" | grep -q '^ejected | quit: DA Holder One, DA Holder Two$' && [ ! -d "$N" ]; then pass "quits the apps using the drive, then ejects it"
  else fail "quits the apps using the drive, then ejects it"; fi
  grep '^Notification:' "$WORK/night.log" | sed 's/^/  /'
  if grep -qE '^Notification: Drive Ejected \| DA Night \| Ejected on schedule after quitting DA Holder One and DA Holder Two\. Safe to unplug · [0-9]' "$WORK/night.log"
  then pass "its alert says it was ejected on schedule, and which apps quit"
  else fail "its alert says it was ejected on schedule, and which apps quit"; fi

  fresh_drive "DA Night"
  hold "DA Stubborn" "$N/draft.txt" --refuse-quit
  r=$(GRACE=3 night); echo "  an app that won't quit (asking to save): $r"
  if echo "$r" | grep -q '^forced' && [ ! -d "$N" ]; then pass "an app that won't quit gets a minute, then the drive is force ejected"
  else fail "an app that won't quit gets a minute, then the drive is force ejected"; fi
  if running "DA Stubborn"; then pass "the app itself keeps running, so nothing unsaved in it is lost"
  else fail "the app itself keeps running, so nothing unsaved in it is lost"; fi
  if grep -q 'Force eject: disk' "$WORK/night.log" && grep -qE '^Notification: Drive Ejected \| DA Night \| Force ejected on schedule: DA Stubborn wouldn’t let go\.' "$WORK/night.log"
  then pass "a forced eject counts as an eject, and its alert says what wouldn't let go"
  else fail "a forced eject counts as an eject, and its alert says what wouldn't let go"; grep -v '^$' "$WORK/night.log" | tail -5 | sed 's/^/    /'; fi
  pkill -f "$WORK/DA Stubborn" 2>/dev/null

  fresh_drive "DA Night"
  hold "DA Holder One" "$N/one.txt"
  r=$(night --only-if-free); echo "  \"only if nothing is using it\", with an app using it: $r"
  if echo "$r" | grep -q '^skipped' && [ -d "$N" ] && running "DA Holder One"; then pass "\"only if nothing is using it\" leaves the drive and the app alone"
  else fail "\"only if nothing is using it\" leaves the drive and the app alone"; fi
  pkill -f "$WORK/DA Holder" 2>/dev/null; sleep 1
  r=$(night --only-if-free); echo "  and once nothing is using it: $r"
  if [ "$r" = ejected ] && [ ! -d "$N" ]; then pass "and ejects it once nothing is using it"
  else fail "and ejects it once nothing is using it"; fi
else
  fail "the stand-in apps compile"
fi

echo
echo "== Keep the Mac awake while a drive is connected"
awake() { pmset -g assertions | grep "pid $AWAKE_PID(" | grep 'Disk Alert: keeping the Mac awake' | grep -c 'DA Awake'; }
mkdir -p "$SUPPORT"; echo '{"keepAwake": true}' > "$SUPPORT/settings.json"
DISKALERT_TEST_IMAGES_COUNT=1 "$AGENT" > "$WORK/awake.log" 2>&1 & AWAKE_PID=$!
sleep 5
[ "$(awake)" = 0 ] && pass "nothing connected: the Mac can sleep" || fail "nothing connected: the Mac can sleep"
hdiutil create -quiet -size 20m -fs HFS+ -volname "DA Awake" "$WORK/awake.dmg"; hdiutil attach -quiet -nobrowse "$WORK/awake.dmg"; sleep 2
pmset -g assertions | grep "pid $AWAKE_PID(" | sed 's/^ */  macOS reports: /'
[ "$(awake)" -ge 1 ] && pass "a drive connects: Disk Alert keeps the Mac awake (the screen can still sleep)" || fail "a drive connects: Disk Alert keeps the Mac awake"
pmset -g assertions | grep "pid $AWAKE_PID(" | grep -q PreventUserIdleSystemSleep && pass "with a kind of hold that lets the display turn off" || fail "with a kind of hold that lets the display turn off"
hdiutil detach -quiet "/Volumes/DA Awake"; sleep 2
[ "$(awake)" = 0 ] && pass "the drive is ejected: the Mac can sleep again" || fail "the drive is ejected: the Mac can sleep again"
hdiutil attach -quiet -nobrowse "$WORK/awake.dmg"; sleep 2
echo '{"keepAwake": false}' > "$SUPPORT/settings.json"; "$WORK/drive" notify-settings x; sleep 1
[ "$(awake)" = 0 ] && pass "turning the setting off lets the Mac sleep at once" || fail "turning the setting off lets the Mac sleep at once"
echo '{"keepAwake": true, "overnightDrives": ["some other drive"]}' > "$SUPPORT/settings.json"; "$WORK/drive" notify-settings x; sleep 1
[ "$(awake)" = 0 ] && pass "a drive that isn't one of the chosen drives doesn't keep it awake" || fail "a drive that isn't one of the chosen drives doesn't keep it awake"
kill "$AWAKE_PID" 2>/dev/null; hdiutil detach -quiet -force "/Volumes/DA Awake" 2>/dev/null
grep -E '^(Keep awake|Scheduled)' "$WORK/awake.log" | sed 's/^/  agent: /'

echo
echo "== Keep awake with the lid closed (the helper with a stand-in for pmset, run as you)"
hdiutil detach -quiet "/Volumes/DA Before" 2>/dev/null   # only DA Lid is connected for these
REQ="$WORK/lid-awake"; PMLOG="$WORK/pmset.log"; : > "$PMLOG"
PMNOW="$WORK/pmset-now"; echo " SleepDisabled		0" > "$PMNOW"
printf '#!/bin/bash\necho "$*" >> "%s"\necho " SleepDisabled		$3" > "%s"\n' "$PMLOG" "$PMNOW" > "$WORK/fake-pmset"; chmod +x "$WORK/fake-pmset"
DISKALERT_LID_REQUEST="$REQ" DISKALERT_HELPER_PMSET="$WORK/fake-pmset" DISKALERT_HELPER_MARK="$WORK/lid-mark" DISKALERT_HELPER_READ="$PMNOW" \
  "$BUILD/Disk Alert.app/Contents/MacOS/DiskAlertLidHelper" 2> "$WORK/helper.log" & HELPER_PID=$!
lid_agent() { # lid_agent [VAR=value...]: starts the agent with the lid tests' settings
  env DISKALERT_TEST_IMAGES_COUNT=1 DISKALERT_LID_REQUEST="$REQ" DISKALERT_TEST_TICK=2 DISKALERT_TEST_LID=open "$@" \
    "$AGENT" >> "$WORK/lid.log" 2>&1 & LID_PID=$!
  sleep 5
}
last_pmset() { tail -1 "$PMLOG"; }
L="/Volumes/DA Lid"
hdiutil create -quiet -size 20m -fs HFS+ -volname "DA Lid" "$WORK/lid.dmg"
echo '{"keepAwake": true, "keepAwakeLidClosed": true}' > "$SUPPORT/settings.json"
lid_agent
[ ! -e "$REQ" ] && [ ! -s "$PMLOG" ] && pass "nothing connected: lid-close sleep untouched" || fail "nothing connected: lid-close sleep untouched"
hdiutil attach -quiet -nobrowse "$WORK/lid.dmg"; sleep 3
[ "$(cat "$REQ" 2>/dev/null)" = "$LID_PID" ] && [ "$(last_pmset)" = "-a disablesleep 1" ] \
  && pass "a drive connects: lid-close sleep turned off" || fail "a drive connects: lid-close sleep turned off ($(last_pmset))"
echo " SleepDisabled		0" > "$PMNOW"; sleep 3   # as macOS does when the charger is plugged in or unplugged
[ "$(last_pmset)" = "-a disablesleep 1" ] && grep -q "turning it off again" "$WORK/helper.log" \
  && pass "macOS turns lid-close sleep back on by itself: the helper turns it off again" \
  || fail "macOS turns lid-close sleep back on by itself: the helper turns it off again"
hdiutil detach -quiet "$L"; sleep 3
[ ! -e "$REQ" ] && [ "$(last_pmset)" = "-a disablesleep 0" ] \
  && pass "the drive is ejected: normal sleep back within seconds" || fail "the drive is ejected: normal sleep back within seconds"
hdiutil attach -quiet -nobrowse "$WORK/lid.dmg"; sleep 3
echo '{"keepAwake": true, "keepAwakeLidClosed": false}' > "$SUPPORT/settings.json"; "$WORK/drive" notify-settings x; sleep 2
[ ! -e "$REQ" ] && [ "$(last_pmset)" = "-a disablesleep 0" ] && pass "turning the option off: normal sleep back" || fail "turning the option off: normal sleep back"
echo '{"keepAwake": true, "keepAwakeLidClosed": true}' > "$SUPPORT/settings.json"; "$WORK/drive" notify-settings x; sleep 3
kill "$LID_PID"; sleep 2
[ ! -e "$REQ" ] && [ "$(last_pmset)" = "-a disablesleep 0" ] && pass "Disk Alert quits: normal sleep back" || fail "Disk Alert quits: normal sleep back"
lid_agent; sleep 1
[ "$(last_pmset)" = "-a disablesleep 1" ] || fail "(setup: the agent asks again)"
kill -9 "$LID_PID"; sleep 3
[ -e "$REQ" ] && [ "$(last_pmset)" = "-a disablesleep 0" ] && pass "Disk Alert crashes: the helper notices and puts normal sleep back" \
  || fail "Disk Alert crashes: the helper notices and puts normal sleep back"
echo "99999" > "$REQ"; sleep 2
[ "$(last_pmset)" = "-a disablesleep 0" ] && pass "a request from something that isn't Disk Alert is ignored" || fail "a request from something that isn't Disk Alert is ignored"
rm -f "$REQ"
lid_agent DISKALERT_TEST_BATTERY=15; sleep 6
[ -d "$L" ] && pass "low battery with the lid open: nothing happens (someone is there)" || fail "low battery with the lid open: nothing happens"
kill "$LID_PID"; sleep 1
lid_agent DISKALERT_TEST_LID=closed DISKALERT_TEST_BATTERY=15
for _ in $(seq 20); do [ -d "$L" ] || break; sleep 1; done; sleep 3
grep -E '^Notification: (Battery|Drive Ejected)' "$WORK/lid.log" | sed 's/^/  /'
if [ ! -d "$L" ] && grep -q '^Notification: Battery at 15% | DA Lid | The lid is closed' "$WORK/lid.log" \
  && grep -qE '^Notification: Drive Ejected \| DA Lid \| Ejected so the Mac could sleep \(the battery was low\)\. Safe to unplug' "$WORK/lid.log"
then pass "lid closed, battery under 20%: ejects the drive and says why"; else fail "lid closed, battery under 20%: ejects the drive and says why"; fi
[ ! -e "$REQ" ] && [ "$(last_pmset)" = "-a disablesleep 0" ] && pass "then lets the Mac sleep" || fail "then lets the Mac sleep"
kill "$LID_PID"; sleep 1
hdiutil attach -quiet -nobrowse "$WORK/lid.dmg"; sleep 1
lid_agent DISKALERT_TEST_LID=closed DISKALERT_TEST_BATTERY=80 DISKALERT_TEST_HOT=1
for _ in $(seq 20); do [ -d "$L" ] || break; sleep 1; done; sleep 3
if [ ! -d "$L" ] && grep -q '^Notification: Mac is getting hot | DA Lid' "$WORK/lid.log" && [ "$(last_pmset)" = "-a disablesleep 0" ]
then pass "lid closed, Mac hot: ejects the drive, then lets the Mac sleep"; else fail "lid closed, Mac hot: ejects the drive, then lets the Mac sleep"; fi
kill "$LID_PID" 2>/dev/null; sleep 1
hdiutil attach -quiet -nobrowse "$WORK/lid.dmg"; sleep 1
lid_agent; sleep 1
kill "$HELPER_PID"; sleep 1
[ "$(last_pmset)" = "-a disablesleep 0" ] && pass "stopping the helper itself puts normal sleep back" || fail "stopping the helper itself puts normal sleep back"
kill "$LID_PID" 2>/dev/null; hdiutil detach -quiet -force "$L" 2>/dev/null
grep '^Lid closed' "$WORK/lid.log" | sort | uniq -c | sed 's/^/  agent: /'
real=$(cat "$WORK/lid.log" "$WORK/awake.log" | grep -E '^(Lid closed: keeping awake|Keep awake: on) \(' | sed 's/.*(\(.*\)).*/\1/' | tr ',' '\n' | sed 's/^ *//' | grep -v '^DA ' | sort -u)
[ -z "$real" ] && pass "the tests only ever covered test disk images, never a real drive" || fail "the tests covered a real drive: $real"
sed 's/^[^ ]* /  helper: /' "$WORK/helper.log" | sort | uniq -c

echo
echo "== Release notes scroll with a mouse wheel"
out=$(perl -e 'alarm 30; exec @ARGV' "$BUILD/Disk Alert.app/Contents/MacOS/DiskAlert" --ui-test-scroll 2>&1); status=$?
echo "$out" | sed 's/^/  /'
if [ "$status" = 0 ] && ! echo "$out" | grep -q '^FAIL'; then pass "mouse-wheel scrolling in the release notes is immediate"
else fail "mouse-wheel scrolling in the release notes is immediate (exit $status)"; fi

echo
echo "== Updating, end to end"
# A copy of the app, labelled as an old version, installs this build's real installer over itself
# the way Check for Updates does after downloading: prepares the new version while still running,
# quits, gets swapped and relaunched, and the new version finishes the progress bar with "Updated".
DMG="$(ls "$BUILD"/*.dmg 2>/dev/null | head -1)"
APPS="$WORK/Apps"; COPY="$APPS/Disk Alert.app"; mkdir -p "$APPS"
REAL_VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$BUILD/Disk Alert.app/Contents/Info.plist")
ditto "$BUILD/Disk Alert.app" "$COPY"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString 0.0.1" -c "Set :DAPrerelease ''" "$COPY/Contents/Info.plist"
codesign --force --sign - --timestamp=none "$COPY" 2>/dev/null
defaults delete app.diskalert updatedFrom 2>/dev/null; defaults delete app.diskalert lastUpdateShown 2>/dev/null
if [ -n "$DMG" ]; then
  out=$(perl -e 'alarm 60; exec @ARGV' "$COPY/Contents/MacOS/DiskAlert" --ui-test-update "$(cd "$(dirname "$DMG")" && pwd)/$(basename "$DMG")" 2>&1); status=$?
  quit=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
  echo "$out" | sed 's/^/  /'
  [ "$status" = 0 ] && pass "the old version prepares the update and quits" || fail "the old version prepares the update and quits (exit $status)"
  # Wait for the new version to open and show "Updated".
  for _ in $(seq 1 100); do defaults read app.diskalert lastUpdateShown >/dev/null 2>&1 && break; sleep 0.2; done
  back=$(perl -MTime::HiRes=time -e 'printf "%.2f", time')
  shown=$(defaults read app.diskalert lastUpdateShown 2>/dev/null)
  installed=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$COPY/Contents/Info.plist" 2>/dev/null)
  echo "  installed version: $installed (expected $REAL_VERSION); the new version said: Updated to $shown"
  echo "  from the old version quitting to the new one showing Updated: $(perl -e "printf '%.1f', $back - $quit") s"
  [ "$installed" = "$REAL_VERSION" ] && pass "the new version replaced the old one" || fail "the new version replaced the old one"
  [ -n "$shown" ] && pass "the new version opened and showed Updated" || fail "the new version opened and showed Updated"
  if [ ! -e "$APPS/.Disk Alert update.app" ] && [ ! -e "$COPY.old" ]; then pass "nothing is left behind"
  else fail "nothing is left behind"; ls -la "$APPS"; fi
  codesign --verify --deep --strict "$COPY" 2>/dev/null && pass "the installed app is intact (signature checks out)" || fail "the installed app is intact (signature checks out)"
  ! defaults read app.diskalert updatedFrom >/dev/null 2>&1 && pass "the update note was cleared" || fail "the update note was cleared"
else
  fail "found this build's installer"
fi
pkill -f "$COPY/Contents/MacOS/DiskAlert" 2>/dev/null

echo
# If Disk Alert crashed during any of this, show macOS's crash report.
for report in $(ls -t "$HOME/Library/Logs/DiagnosticReports"/DiskAlert* 2>/dev/null | head -2); do
  fail "Disk Alert crashed: $report"
  head -c 6000 "$report" | sed 's/^/    /'
done

echo
echo "History:"; history | sed 's/^/  /'
echo "Agent output:"; sed 's/^/  /' "$WORK/agent.log"

kill "$AGENT_PID" 2>/dev/null
hdiutil detach -quiet "/Volumes/DA Before" 2>/dev/null
hdiutil detach -quiet "/Volumes/DA Test" 2>/dev/null
hdiutil detach -quiet -force "$BUSY" 2>/dev/null

echo
[ "$FAILED" = 0 ] && echo "All tests passed." || echo "Some tests failed."
exit "$FAILED"

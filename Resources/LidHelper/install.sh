#!/bin/bash
# Installs or removes Disk Alert's lid helper. Disk Alert runs this as root, after macOS asks for
# the admin password:
#   install.sh install <helper binary> <user>
#   install.sh uninstall
set -euo pipefail
LABEL=app.diskalert.lidhelper
BIN=/Library/PrivilegedHelperTools/$LABEL
PLIST=/Library/LaunchDaemons/$LABEL.plist
DIR="/Library/Application Support/Disk Alert"

case "${1:-}" in
install)
  launchctl bootout "system/$LABEL" 2>/dev/null || true
  mkdir -p /Library/PrivilegedHelperTools
  cp "$2" "$BIN.new" && mv -f "$BIN.new" "$BIN"
  chown root:wheel "$BIN"; chmod 755 "$BIN"
  cat > "$PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>$BIN</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardErrorPath</key><string>/Library/Logs/Disk Alert Lid Helper.log</string>
</dict></plist>
PLIST
  chown root:wheel "$PLIST"; chmod 644 "$PLIST"
  # Where the agent (running as you) leaves its request. Only you can write in it.
  mkdir -p "$DIR"; chown "$3" "$DIR"; chmod 755 "$DIR"
  launchctl bootstrap system "$PLIST"
  echo "Installed"
  ;;
uninstall)
  launchctl bootout "system/$LABEL" 2>/dev/null || true
  rm -f "$BIN" "$PLIST" "$DIR/lid-awake" /var/db/app.diskalert.lidhelper.on
  pmset -a disablesleep 0
  echo "Removed"
  ;;
*) echo "Usage: $0 install <helper> <user> | uninstall"; exit 2 ;;
esac

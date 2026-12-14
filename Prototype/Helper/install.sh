#!/bin/bash
# Installs (or updates) the helper from the copy inside Nothering Link.app. The app runs this as
# root after asking for an administrator password; everything it needs sits beside it.
#
# Root-owned copies go to /usr/local/libexec/nothering-tun, so nothing a normal user can edit ever
# runs as root, and a LaunchDaemon keeps helper.sh running.

SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="/usr/local/libexec/nothering-tun"
LABEL="local.nothering-tun.helper"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
PIDF="/var/run/nothering-tun.pid"
LOG="/var/log/nothering-tun.log"
FILES="tun helper.sh config.json no-quic.json sing-box nothering-p2p-link p2p-secret VERSION"

[ "$(id -u)" -eq 0 ] || { echo "install.sh has to run as root: use Set Up in Nothering Link."; exit 1; }
for f in $FILES; do [ -f "$SRC/$f" ] || { echo "missing from the app: $f"; exit 1; }; done

# If the Mac is online only through the iPhone right now, bring that back afterwards.
was_on=0
[ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null && was_on=1

launchctl bootout "system/$LABEL" 2>/dev/null
pkill -f "^$DEST/nothering-p2p-link --secret-file" 2>/dev/null
[ -x "$DEST/tun" ] && "$DEST/tun" off >/dev/null 2>&1

rm -rf "$DEST"
mkdir -p "$DEST" || { echo "can't create $DEST"; exit 1; }
for f in $FILES; do cp "$SRC/$f" "$DEST/$f" || { echo "copy failed: $f"; exit 1; }; done
chown -R root:wheel "$DEST"
chmod 755 "$DEST" "$DEST/tun" "$DEST/helper.sh" "$DEST/sing-box" "$DEST/nothering-p2p-link"
chmod 644 "$DEST/config.json" "$DEST/no-quic.json" "$DEST/VERSION"
chmod 600 "$DEST/p2p-secret"
# An app that arrived by AirDrop or a download is quarantined, and so are copies made from it.
xattr -dr com.apple.quarantine "$DEST" 2>/dev/null

cat > "$PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$DEST/helper.sh</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>AbandonProcessGroup</key><true/>
  <key>StandardErrorPath</key><string>$LOG</string>
</dict>
</plist>
EOF
chown root:wheel "$PLIST"; chmod 644 "$PLIST"

launchctl bootstrap system "$PLIST" || { echo "the helper didn't load"; exit 1; }
echo "[$(date '+%F %T')] installed helper $(cat "$DEST/VERSION")" >> "$LOG"
echo "helper installed"

if [ "$was_on" -eq 1 ]; then
  for _ in $(seq 1 30); do
    [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null && { echo "interface back on"; exit 0; }
    sleep 1
  done
  echo "the interface didn't come back by itself within 30 seconds"
fi
exit 0

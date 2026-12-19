#!/bin/bash
# Removes the helper and everything it installed, the pairing with the iPhone included: after
# this the Mac has to be paired again. The app runs this as root after asking for an
# administrator password. Nothering Link.app itself and its settings are left alone.

DEST="/usr/local/libexec/nothering-tun"
LABEL="local.nothering-tun.helper"
PLIST="/Library/LaunchDaemons/$LABEL.plist"

[ "$(id -u)" -eq 0 ] || { echo "uninstall.sh has to run as root: use Remove Helper in Nothering Link."; exit 1; }

launchctl bootout "system/$LABEL" 2>/dev/null
pkill -f "^$DEST/nothering-p2p-link --secret-file" 2>/dev/null
[ -x "$DEST/tun" ] && "$DEST/tun" off >/dev/null 2>&1
rm -f "$PLIST" /var/run/nothering-link.json /var/run/nothering-tun.pid /var/run/nothering-tun-watchdog.pid /var/run/nothering-tun.quic /var/db/nothering-tun.cache.db
rm -rf "$DEST"
echo "[$(date -u +%FT%TZ)] uninstall: removed helper" >> /var/log/nothering-tun.log
echo "helper removed"

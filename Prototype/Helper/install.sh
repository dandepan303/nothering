#!/bin/bash
# Installs (or updates) the helper from the copy inside Nothering Link.app. The app runs this as
# root after asking for an administrator password; everything it needs sits beside it.
#
#   install.sh [user]
#
# <user> (the app passes the one running it; otherwise whoever is at the screen) is the one
# account that may change the settings, which live in a folder only it and root can write to.
#
# Root-owned copies go to /usr/local/libexec/nothering-tun, so nothing a normal user can edit ever
# runs as root, and a LaunchDaemon keeps helper.sh running.
#
# The app carries no key. The key file is made by Pair iPhone… (pair.sh) and is kept across an
# update, so a Mac that is already paired, or was set up before pairing with the secret from
# then, goes on reaching its iPhone.

SRC="$(cd "$(dirname "$0")" && pwd)"
DEST="/usr/local/libexec/nothering-tun"
LABEL="local.nothering-tun.helper"
PLIST="/Library/LaunchDaemons/$LABEL.plist"
PIDF="/var/run/nothering-tun.pid"
LOG="/var/log/nothering-tun.log"
KEYS="$DEST/p2p-secret"
CONF="/Library/Application Support/Nothering Link"
OLDCONF="/Users/Shared"
FLAGS="nothering-tun.auto-off nothering-link.standby-off nothering-tun.prefer-phone nothering-tun.no-quic nothering-link.no-mux"
OWNER="${1:-$(stat -f %Su /dev/console)}"
id -u "$OWNER" >/dev/null 2>&1 || OWNER=root
FILES="tun helper.sh config.json no-quic.json sing-box nothering-p2p-link VERSION"
# How many files the helper, and with it the link and sing-box, may hold open: a daemon starts
# out with 256, and every connection the Mac makes through the iPhone is one in each of them.
# The link raises its own limit when it starts, as far as the system lets a process go (10240);
# this gives all three the same from the start, whatever they do themselves.
FILES_LIMIT=10240

[ "$(id -u)" -eq 0 ] || { echo "install.sh has to run as root: use Set Up in Nothering Link."; exit 1; }
for f in $FILES; do [ -f "$SRC/$f" ] || { echo "missing from the app: $f"; exit 1; }; done

# If the Mac is online only through the iPhone right now, bring that back afterwards.
was_on=0
[ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null && was_on=1

launchctl bootout "system/$LABEL" 2>/dev/null
pkill -f "^$DEST/nothering-p2p-link --secret-file" 2>/dev/null
[ -x "$DEST/tun" ] && "$DEST/tun" off >/dev/null 2>&1

# The keys are set aside while the folder is replaced, where only root can read them.
KEPT=""
if [ -s "$KEYS" ]; then
  KEPT="$(mktemp /var/root/nothering-keys.XXXXXX 2>/dev/null || mktemp)" && chmod 600 "$KEPT" && cp "$KEYS" "$KEPT" \
    || { echo "can't set the keys aside: nothing was changed"; exit 1; }
fi

rm -rf "$DEST"
mkdir -p "$DEST" || { echo "can't create $DEST${KEPT:+ (the keys are in $KEPT)}"; exit 1; }
# Back first, so that nothing that goes wrong below leaves the Mac without them.
if [ -n "$KEPT" ]; then
  cp "$KEPT" "$KEYS" && chmod 600 "$KEYS" && rm -f "$KEPT" || { echo "the keys couldn't be put back: they are in $KEPT"; exit 1; }
fi
for f in $FILES; do cp "$SRC/$f" "$DEST/$f" || { echo "copy failed: $f"; exit 1; }; done
chown -R root:wheel "$DEST"
chmod 755 "$DEST" "$DEST/tun" "$DEST/helper.sh" "$DEST/sing-box" "$DEST/nothering-p2p-link"
chmod 644 "$DEST/config.json" "$DEST/no-quic.json" "$DEST/VERSION"
[ -f "$KEYS" ] && chmod 600 "$KEYS"

# The settings: once in /Users/Shared, where any account could switch the Mac to the iPhone or
# turn the link off. What was there is carried over (only plain files, and the one word the
# connect-via setting may hold), then removed.
if [ ! -d "$CONF" ] || [ -L "$CONF" ]; then rm -f "$CONF"; mkdir -p "$CONF"; fi
chown "$OWNER:admin" "$CONF" && chmod 755 "$CONF"
for f in $FLAGS; do
  if [ -f "$OLDCONF/$f" ] && [ ! -L "$OLDCONF/$f" ]; then touch "$CONF/$f"; chown "$OWNER" "$CONF/$f"; fi
  rm -f "$OLDCONF/$f"
done
if [ -f "$OLDCONF/nothering-link.via" ] && [ ! -L "$OLDCONF/nothering-link.via" ]; then
  case "$(head -c 16 "$OLDCONF/nothering-link.via" | tr -d '[:space:]')" in
    cable) echo cable > "$CONF/nothering-link.via" ;;
    wireless) echo wireless > "$CONF/nothering-link.via" ;;
  esac
  [ -f "$CONF/nothering-link.via" ] && chown "$OWNER" "$CONF/nothering-link.via"
fi
rm -f "$OLDCONF/nothering-link.via"
# The log names every site visited: root and administrators may read it, nobody else.
touch "$LOG" && chgrp admin "$LOG" "$LOG.old" 2>/dev/null; chmod 640 "$LOG" "$LOG.old" 2>/dev/null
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
  <key>SoftResourceLimits</key><dict><key>NumberOfFiles</key><integer>$FILES_LIMIT</integer></dict>
  <key>HardResourceLimits</key><dict><key>NumberOfFiles</key><integer>$FILES_LIMIT</integer></dict>
</dict>
</plist>
EOF
chown root:wheel "$PLIST"; chmod 644 "$PLIST"

launchctl bootstrap system "$PLIST" || { echo "the helper didn't load"; exit 1; }
echo "[$(date -u +%FT%TZ)] install: installed helper $(cat "$DEST/VERSION")" >> "$LOG"
if [ -f "$KEYS" ]; then echo "helper installed"; else echo "helper installed: not paired yet"; fi

if [ "$was_on" -eq 1 ]; then
  for _ in $(seq 1 30); do
    [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null && { echo "interface back on"; exit 0; }
    sleep 1
  done
  echo "the interface didn't come back by itself within 30 seconds"
fi
exit 0

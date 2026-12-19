#!/bin/bash
# Installs a new pairing's key for the helper. Nothering Link runs this as root, after asking for
# an administrator password, when Pair iPhone… is chosen:
#
#   pair.sh <file>
#
# <file> holds the pairing's code (what the app then shows as a QR code), readable by its owner
# only. The key is never an argument, and nothing here prints or logs it.
#
# The new pairing takes the place of the one before it. The secret from before pairing, if this
# Mac still holds one, stays below it: the link uses it for as long as the iPhone doesn't take
# the pairing, so an iPhone still on the old build goes on working until it is updated and has
# scanned the code. The helper drops it once the iPhone has answered to the pairing.

HERE="$(cd "$(dirname "$0")" && pwd)"
DEST="/usr/local/libexec/nothering-tun"
KEYS="$DEST/p2p-secret"
LOG="/var/log/nothering-tun.log"
SRC="${1:-}"

[ "$(id -u)" -eq 0 ] || { echo "pair.sh has to run as root: use Pair iPhone… in Nothering Link."; exit 1; }
[ -d "$DEST" ] || { echo "the helper isn't set up yet: choose Set Up first."; exit 1; }
# A link from before pairing takes the whole key file for one secret: with a pairing above its
# secret it would reach nothing. So the helper has to be this app's own before it is given one.
cmp -s "$HERE/VERSION" "$DEST/VERSION" || { echo "the helper is from another version of Nothering Link: choose Update Helper… first."; exit 1; }
[ -n "$SRC" ] && [ -f "$SRC" ] || { echo "no pairing to install"; exit 1; }

IFS= read -r code < "$SRC"
# The same shape the link reads: version 1, an ID of 8 hex digits, a key of 43 characters, a name.
if ! printf '%s' "$code" | grep -Eq '^nothering-pair:1:[0-9a-f]{8}:[A-Za-z0-9_-]{43}:[A-Za-z0-9_-]*$'; then
  echo "that is not a pairing"; exit 1
fi
id="${code#nothering-pair:1:}"; id="${id%%:*}"

umask 077
{
  printf '%s\n' "$code"
  if [ -f "$KEYS" ]; then grep -v '^nothering-pair:' "$KEYS"; fi
} > "$KEYS.new" || { rm -f "$KEYS.new"; echo "can't write the key"; exit 1; }
chown root:wheel "$KEYS.new"
chmod 600 "$KEYS.new"
mv -f "$KEYS.new" "$KEYS" || { rm -f "$KEYS.new"; echo "can't put the key in place"; exit 1; }

# The link reads its keys again when told to, and goes on with what it is doing.
pkill -HUP -f "^$DEST/nothering-p2p-link --secret-file" 2>/dev/null
# The ID names the key in the clear on the air; it is no secret.
echo "[$(date -u +%FT%TZ)] pair: paired: key $id" >> "$LOG"
echo "paired"

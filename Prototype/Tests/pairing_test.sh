#!/bin/bash
# Checks what the root scripts do with the key file, without root: pair.sh, install.sh and the
# helper's own tidying run here with their folders moved to a temporary one, and the commands
# that need root (launchctl, chown) or would touch what is installed (pkill) made to do nothing.
# Run by run.sh, after it has built pairing-checks, which makes the pairings and reads the key
# file back as the link does.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
HELPER="$HERE/../Helper"
CHECKS="$HERE/../build/tests/pairing-checks"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
failed=0
checks=0

check() { # <what> <command…>
  local what="$1"; shift
  checks=$((checks + 1))
  if ! "$@" >/dev/null 2>&1; then failed=$((failed + 1)); echo "FAILED: $what"; fi
}
is() { [ "$1" = "$2" ]; }
mode() { stat -f %Lp "$1"; }

DEST="$T/dest"
KEYS="$DEST/p2p-secret"
OLD="00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

# pair.sh, as root would run it. Its signal to the link goes to a file instead.
sed -e "s#^DEST=.*#DEST=\"$DEST\"#" -e "s#^LOG=.*#LOG=\"$T/log\"#" -e '/id -u/d' -e '/^chown /d' -e "s#^pkill .*#echo told >> \"$T/signals\"#" "$HELPER/pair.sh" > "$T/pair.sh"
pair() { bash "$T/pair.sh" "$@"; }

first="$("$CHECKS" --pair "$T/code1" "$T/unused")"
second="$("$CHECKS" --pair "$T/code2" "$T/unused")"

check "pairing before the helper is set up is refused" bash -c "! bash '$T/pair.sh' '$T/code1'"
check "and leaves nothing behind" test ! -e "$DEST"

# A helper from before pairing (or any other than this app's own) would misread the key file.
mkdir -p "$DEST"
echo "this app's" > "$T/VERSION"
echo "another" > "$DEST/VERSION"
printf '%s' "$OLD" > "$KEYS"
check "pairing with a helper from another version of the app is refused" bash -c "! bash '$T/pair.sh' '$T/code1'"
check "and leaves its key as it was" is "$(cat "$KEYS")" "$OLD"
rm -f "$KEYS"
cp "$T/VERSION" "$DEST/VERSION"

out="$(pair "$T/code1")"
check "a pairing is installed" is "$out" "paired"
check "the key file then holds the pairing's code, and only it" diff "$T/code1" <(tr -d '\n' < "$KEYS")
check "the link reads it as that pairing's key" is "$("$CHECKS" --keys "$KEYS")" "$first"
check "the key file is readable by its owner only" is "$(mode "$KEYS")" 600
check "the log names the pairing by its ID" grep -q "paired: key $first" "$T/log"
check "the link is told to read its keys again" is "$(wc -l < "$T/signals" | tr -d ' ')" 1
key="$(cut -d: -f4 "$T/code1")"
check "and nothing printed or logged holds the key" bash -c "! grep -qF '$key' '$T/log' && ! printf '%s' '$out' | grep -qF '$key'"

# A Mac set up before pairing: the secret from then stays below the pairing.
printf '%s' "$OLD" > "$KEYS"
pair "$T/code1" >/dev/null
check "pairing keeps the secret from before pairing, below the pairing" is "$("$CHECKS" --keys "$KEYS")" "$first old"
check "the secret is kept as it was" is "$(sed -n 2p "$KEYS")" "$OLD"
pair "$T/code2" >/dev/null
check "pairing again replaces the pairing, not the old secret" is "$("$CHECKS" --keys "$KEYS")" "$second old"
check "the key file has two lines" is "$(wc -l < "$KEYS" | tr -d ' ')" 2
check "still readable by its owner only" is "$(mode "$KEYS")" 600

# What isn't a pairing changes nothing.
before="$(cat "$KEYS")"
bad() { printf '%s\n' "$1" > "$T/bad"; ! pair "$T/bad"; }
check "a code of another version is refused" bad "$(sed 's/^nothering-pair:1:/nothering-pair:2:/' "$T/code2")"
check "a code with a short key is refused" bad "$(sed 's/.:\([^:]*\)$/:\1/' "$T/code2")"
check "a code with a field too many is refused" bad "$(cat "$T/code2"):more"
check "the old secret itself is refused" bad "$OLD"
check "a code with a shell's worth of trouble in it is refused" bad 'nothering-pair:1:$(touch '"$T"'/owned):x:y'
check "an empty file is refused" bad ""
check "a missing file is refused" bash -c "! bash '$T/pair.sh' '$T/nothing-here'"
check "no file given is refused" bash -c "! bash '$T/pair.sh'"
check "and none of that changed the key file" is "$(cat "$KEYS")" "$before"
check "or told the link anything" is "$(wc -l < "$T/signals" | tr -d ' ')" 3
check "or ran anything" test ! -e "$T/owned"
check "or left a half-written file" test ! -e "$KEYS.new"

# install.sh: an update keeps the keys.
mkdir -p "$T/app" "$T/tmp"
for f in tun helper.sh config.json no-quic.json sing-box nothering-p2p-link; do echo "new $f" > "$T/app/$f"; done
echo "abc123" > "$T/app/VERSION"
{
  echo '#!/bin/bash'
  echo 'launchctl() { :; }; chown() { :; }; pkill() { :; }; xattr() { :; }'
  sed -e "s#^DEST=.*#DEST=\"$DEST\"#" -e "s#^PLIST=.*#PLIST=\"$T/helper.plist\"#" -e "s#^PIDF=.*#PIDF=\"$T/pid\"#" \
      -e "s#^LOG=.*#LOG=\"$T/log\"#" -e "s#^CONF=.*#CONF=\"$T/conf\"#" -e "s#^OLDCONF=.*#OLDCONF=\"$T/shared\"#" \
      -e '/id -u/d' "$HELPER/install.sh" | tail -n +2
} > "$T/app/install.sh"
# Settings from before they moved out of /Users/Shared: a switch, the connect-via setting, a link
# planted where a setting would be, and a word the setting doesn't take.
mkdir -p "$T/shared"
touch "$T/shared/nothering-tun.prefer-phone"
printf 'wireless\n' > "$T/shared/nothering-link.via"
ln -s "$T/elsewhere" "$T/shared/nothering-tun.auto-off"
echo "from the last version" > "$DEST/stale"
before="$(cat "$KEYS")"
out="$(TMPDIR="$T/tmp" bash "$T/app/install.sh")"
check "an update says the helper is installed" is "$out" "helper installed"
check "an update keeps the key file as it was" is "$(cat "$KEYS")" "$before"
check "readable by its owner only" is "$(mode "$KEYS")" 600
check "replaces the helper's files" is "$(cat "$DEST/helper.sh")" "new helper.sh"
check "clears out what the last version left" test ! -e "$DEST/stale"
check "and leaves no copy of the keys behind" bash -c "[ -z \"\$(ls -A '$T/tmp')\" ]"
check "moves the settings out of /Users/Shared" bash -c "[ -z \"\$(ls -A '$T/shared')\" ]"
check "into their own folder, which only its owner can write to" is "$(mode "$T/conf")" 755
check "a switch that was on stays on" test -e "$T/conf/nothering-tun.prefer-phone"
check "and the connect-via setting is kept" is "$(cat "$T/conf/nothering-link.via")" wireless
check "but a link in its place is not followed" test ! -e "$T/conf/nothering-tun.auto-off"
check "the log is readable by root and administrators only" is "$(mode "$T/log")" 640
check "the daemon's settings are well formed" plutil -lint -s "$T/helper.plist"
check "and let the helper and what it starts hold 10240 files open" is \
  "$(plutil -extract SoftResourceLimits.NumberOfFiles raw -o - "$T/helper.plist")/$(plutil -extract HardResourceLimits.NumberOfFiles raw -o - "$T/helper.plist")" 10240/10240

# A Mac set up before pairing, updated: the secret from then is still its key.
printf '%s' "$OLD" > "$KEYS"
TMPDIR="$T/tmp" bash "$T/app/install.sh" >/dev/null
check "an update keeps the secret from before pairing" is "$("$CHECKS" --keys "$KEYS")" "old"

# A first install: no key, and the app carries none.
rm -rf "$DEST"
out="$(TMPDIR="$T/tmp" bash "$T/app/install.sh")"
check "a first install says the Mac isn't paired yet" is "$out" "helper installed: not paired yet"
check "and makes no key file" test ! -e "$KEYS"

# The helper drops the secret from before pairing once the iPhone has answered to the pairing.
sed -e "s#^DIR=.*#DIR=\"$DEST\"#" -e "s#^STATE=.*#STATE=\"$T/state.json\"#" -e "s#^LOG=.*#LOG=\"$T/log\"#" \
    -e 's#^log "started"$#forget_old_secret; exit 0#' "$HELPER/helper.sh" > "$T/helper.sh"
tidy() { echo "{\"key\":\"$1\"}" > "$T/state.json"; bash "$T/helper.sh"; }
{ cat "$T/code2"; echo; echo "$OLD"; } > "$KEYS"
chmod 600 "$KEYS"
tidy "old"
check "while the iPhone answers to the old secret, the helper keeps it" is "$("$CHECKS" --keys "$KEYS")" "$second old"
tidy ""
check "and while it hasn't answered at all" is "$("$CHECKS" --keys "$KEYS")" "$second old"
tidy "$first"
check "and while what it answers to isn't this key file's pairing" is "$("$CHECKS" --keys "$KEYS")" "$second old"
tidy "$second"
check "once the iPhone answers to the pairing, the old secret is dropped" is "$("$CHECKS" --keys "$KEYS")" "$second"
check "the pairing's line is as it was" diff "$T/code2" <(tr -d '\n' < "$KEYS")
check "the key file is still readable by its owner only" is "$(mode "$KEYS")" 600
check "the helper says so, once" is "$(grep -c 'no longer kept' "$T/log")" 1
tidy "$second"
check "and has nothing more to do after that" is "$(grep -c 'no longer kept' "$T/log")" 1

if [ "$failed" -eq 0 ]; then echo "pairing scripts: ok ($checks checks)"; else echo "pairing scripts: $failed of $checks FAILED"; exit 1; fi

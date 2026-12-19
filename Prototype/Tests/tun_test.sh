#!/bin/bash
# Checks how `tun` decides that the internet is reached through the link (reaches_internet),
# without root, an iPhone or a network: the two functions are taken out of the script and run
# here, with curl and sleep played, and a state file written as the link writes it.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
FAILED=0
CHECKS=0

check() { # <what> <condition…>
  local what="$1"; shift
  CHECKS=$((CHECKS + 1))
  if ! "$@"; then echo "FAILED  tun: $what"; FAILED=$((FAILED + 1)); fi
}

eval "$(sed -n '/^CHECK=/p; /^heard_ago() {/,/^}/p; /^reaches_internet() {/,/^}/p' "$HERE/../Helper/tun")"
PORT=11081
STATE="$T/state.json"

# curl fails as often as PLAN says before it gets through, and says what it was given; sleep
# only notes how long it was asked for. SPENT adds up what a real run would have taken, a
# failed try counting for its whole time and one that gets through for none.
curl() {
  local each=""
  while [ $# -gt 0 ]; do
    case "$1" in --max-time) each="$2"; shift ;; --socks5-hostname) VIA="$2"; shift ;; -*) ;; *) URL="$1" ;; esac
    shift
  done
  TRIES=$((TRIES + 1)); EACH="$each"
  if [ "$TRIES" -gt "$PLAN" ]; then return 0; fi
  SPENT=$((SPENT + each)); return 28
}
sleep() { SPENT=$((SPENT + $1)); GAPS="$GAPS $1"; }

run() { # <seconds since the iPhone was heard from, or "never"> <tries that fail first>
  if [ "$1" = never ]; then echo '{"answered":0}' > "$STATE"; else echo "{\"answered\":$(($(date +%s) - $1)).25}" > "$STATE"; fi
  PLAN="$2"; TRIES=0; SPENT=0; GAPS=""; EACH=""; URL=""; VIA=""
  if reaches_internet; then RESULT=reached; else RESULT=unreached; fi
}

is() { [ "$1" = "$2" ]; }
atmost() { [ "$1" -le "$2" ]; }

# The helper turns the interface on right after the iPhone answered it.
run 2 0
check "a first try that gets through is all there is ($RESULT after $TRIES)" is "$RESULT/$TRIES" reached/1
check "it goes through the link, to the small page ($VIA $URL)" is "$VIA $URL" "127.0.0.1:11081 https://www.apple.com/library/test/success.html"
check "just heard from: a try gets 4 seconds ($EACH)" is "$EACH" 4

# Dec 19: the first two requests were never answered, and the third was at once.
run 2 2
check "two tries that hang and a third that gets through: reached ($RESULT after $TRIES)" is "$RESULT/$TRIES" reached/3
check "in 10 seconds, where it took 24 ($SPENT)" atmost "$SPENT" 10
check "a second apart ($GAPS)" is "$GAPS" " 1 1"

run 2 99
check "an iPhone with no internet is given up on after five tries ($RESULT after $TRIES)" is "$RESULT/$TRIES" unreached/5
check "24 seconds at most, and no wait after the last ($SPENT s,$GAPS)" is "$SPENT/$GAPS" "24/ 1 1 1 1"

# By hand, with nothing heard from the iPhone lately: as it always was.
run 40 1
check "not heard from lately: a try gets 10 seconds ($EACH), 2 apart ($GAPS)" is "$EACH/$GAPS" "10/ 2"
run never 99
check "never heard from: three tries of 10 seconds ($RESULT after $TRIES, $SPENT s)" is "$RESULT/$TRIES/$SPENT" unreached/3/34
rm -f "$STATE"
run 2 0
rm -f "$STATE"; PLAN=0; TRIES=0; EACH=""
reaches_internet || true
check "no state file (the link isn't running): the long tries ($EACH)" is "$EACH" 10

if [ "$FAILED" -eq 0 ]; then echo "tun: ok ($CHECKS checks)"; else echo "tun: $FAILED of $CHECKS failed"; exit 1; fi

#!/bin/bash
# Checks what the helper decides, without root, an iPhone or sing-box: helper.sh runs here with
# its files in a temporary folder, a stand-in for `tun`, and the network, the iPhone's answers,
# the link's "last heard from" and the Mac's sleep played from a script, one step for each of
# the helper's polls.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'kill $(cat "$T/pid" 2>/dev/null) 2>/dev/null || true; rm -rf "$T"' EXIT

cat > "$T/tun" <<'TUN'
#!/bin/bash
case "$1" in
  on)  sleep 600 & echo $! > "$PIDF"; if [ -e "$QUIC" ]; then echo refused > "$QUICF"; else echo allowed > "$QUICF"; fi ;;
  off) kill "$(cat "$PIDF" 2>/dev/null)" 2>/dev/null; rm -f "$PIDF" "$QUICF" ;;
esac
TUN
chmod +x "$T/tun"

cat > "$T/play.sh" <<'PLAY'
export PIDF QUIC QUICF
real_network() { [ -e "$T/network" ]; }
phone_answers() { [ -e "$T/answers" ]; }
link_start() { :; }
link_stop() { :; }
heard() { echo "{\"answered\":$(($(date +%s) - $1)).5}" > "$STATE"; }
# When the Mac last woke: long ago, until a step says it just did.
wake=0
woke_at() { echo "$wake"; }
step=0
quiet=8   # how long ago the link last heard from the iPhone, in seconds
sleep() {
  step=$((step + 1))
  case $step in
    2)  log "-- the link is busy: asks go unanswered, but the iPhone was heard from 8 seconds ago"; rm -f "$T/answers" ;;
    9)  log "-- the iPhone is gone: nothing heard for a minute"; quiet=60 ;;
    12) log "-- the iPhone is back"; touch "$T/answers"; quiet=8 ;;
    # A wake: the interface stays on while the link reaches the iPhone again, and what went
    # unanswered before the Mac slept doesn't count.
    14) log "-- the Mac goes to sleep on an ask that went unanswered"; rm -f "$T/answers"; quiet=60 ;;
    15) log "-- it wakes six minutes later: every connection is gone, and the iPhone isn't reached yet"; wake=$(date +%s); quiet=360 ;;
    18) log "-- the link has reached the iPhone again"; touch "$T/answers"; quiet=1 ;;
    # A wake with the screen dark lasts a few seconds, too short to reach the iPhone in.
    19) log "-- the Mac wakes with its screen dark, and sleeps again before the iPhone answers"; rm -f "$T/answers"; wake=$(($(date +%s) + 1)); quiet=900 ;;
    21) log "-- it wakes again, and the iPhone answers"; touch "$T/answers"; wake=$(($(date +%s) + 2)) ;;
    # A wake doesn't hide an iPhone that is gone: it only gets a while longer.
    22) log "-- the Mac wakes, and the iPhone is gone"; rm -f "$T/answers"; wake=$(($(date +%s) + 3)) ;;
    24) log "-- it has been awake for 20 seconds, and the iPhone still doesn't answer"; wake=$((wake - 20)) ;;
    27) log "-- Wi-Fi joins, and the iPhone is back"; touch "$T/network" "$T/answers"; quiet=8 ;;
    28) log "-- use the iPhone even on Wi-Fi is switched on"; touch "$PREFER" ;;
    32) log "-- QUIC is refused"; touch "$QUIC" ;;
    36) log "-- use the iPhone even on Wi-Fi is switched off"; rm -f "$PREFER" ;;
    38) exit 0 ;;
  esac
  heard $quiet
}
touch "$T/answers"; heard 1
PLAY

# The helper itself, with its files moved here and the script above read in just before it starts.
sed -e "s#^PIDF=.*#PIDF=\"$T/pid\"#" -e "s#^PAUSE=.*#PAUSE=\"$T/off\"#" -e "s#^LOG=.*#LOG=\"$T/log\"#" \
    -e "s#^STATE=.*#STATE=\"$T/state.json\"#" -e "s#^NOSTANDBY=.*#NOSTANDBY=\"$T/nostandby\"#" \
    -e "s#^PREFER=.*#PREFER=\"$T/prefer\"#" -e "s#^QUIC=.*#QUIC=\"$T/quic\"#" -e "s#^QUICF=.*#QUICF=\"$T/quicf\"#" \
    -e "s#^log \"started\"\$#T=\"$T\"; . \"$T/play.sh\"; log \"started\"#" "$HERE/../Helper/helper.sh" > "$T/helper.sh"
bash "$T/helper.sh"

# What it must have decided, in this order.
expected=(
  "no network and the iPhone answers: turning on"
  "-- the link is busy"
  "-- the iPhone is gone"
  "iPhone stopped answering: turning off"
  "-- the iPhone is back"
  "no network and the iPhone answers: turning on"
  "-- the Mac goes to sleep on an ask that went unanswered"
  "-- it wakes six minutes later"
  "the Mac woke: the iPhone gets 15 seconds to answer again"
  "-- the link has reached the iPhone again"
  "-- the Mac wakes with its screen dark"
  "the Mac woke: the iPhone gets 15 seconds to answer again"
  "-- it wakes again"
  "-- the Mac wakes"
  "the Mac woke: the iPhone gets 15 seconds to answer again"
  "-- it has been awake for 20 seconds"
  "iPhone stopped answering: turning off"
  "-- Wi-Fi joins"
  "-- use the iPhone even on Wi-Fi is switched on"
  "the iPhone answers: turning on in place of Wi-Fi or Ethernet"
  "-- QUIC is refused"
  "QUIC is now refused: starting over"
  "the iPhone answers: turning on in place of Wi-Fi or Ethernet"
  "-- use the iPhone even on Wi-Fi is switched off"
  "Wi-Fi or Ethernet joined: turning off"
)
sed -E 's/^\[[^]]*\] helper: //' "$T/log" | grep -v '^started$' > "$T/said"
printf '%s\n' "${expected[@]}" > "$T/expected"
# Every line the helper wrote has to be one that was expected, in order, and nothing else.
if diff <(sed -E 's/(-- [^:,]*).*/\1/' "$T/said") <(sed -E 's/(-- [^:,]*).*/\1/' "$T/expected") > "$T/diff"; then
  echo "helper: ok (${#expected[@]} decisions as expected)"
else
  echo "helper: FAILED"; cat "$T/diff"; echo "--- it said:"; cat "$T/said"; exit 1
fi

#!/bin/bash
# Checks what the helper decides, without root, an iPhone or sing-box: helper.sh runs here with
# its files in a temporary folder, a stand-in for `tun`, and the network, the iPhone's answers and
# the link's "last heard from" played from a script, one step for each of the helper's polls.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
T="$(mktemp -d)"
trap 'kill $(cat "$T/pid" 2>/dev/null) 2>/dev/null || true; rm -rf "$T"' EXIT

cat > "$T/tun" <<'TUN'
#!/bin/bash
case "$1" in
  on)  sleep 600 & echo $! > "$PIDF"; if [ -e "$QUIC" ]; then echo allowed > "$QUICF"; else echo refused > "$QUICF"; fi ;;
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
step=0
sleep() {
  step=$((step + 1))
  case $step in
    2)  log "-- the link is busy: asks go unanswered, but the iPhone was heard from 8 seconds ago"; rm -f "$T/answers" ;;
    9)  log "-- the iPhone is gone: nothing heard for a minute"; heard 60; return ;;
    12) log "-- Wi-Fi joins, and the iPhone is back"; touch "$T/network" "$T/answers" ;;
    13) log "-- use the iPhone even on Wi-Fi is switched on"; touch "$PREFER" ;;
    17) log "-- QUIC is allowed"; touch "$QUIC" ;;
    21) log "-- use the iPhone even on Wi-Fi is switched off"; rm -f "$PREFER" ;;
    23) exit 0 ;;
  esac
  if [ $step -ge 9 ] && [ $step -lt 12 ]; then heard 60; else heard 8; fi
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
  "-- Wi-Fi joins"
  "-- use the iPhone even on Wi-Fi is switched on"
  "the iPhone answers: turning on in place of Wi-Fi or Ethernet"
  "-- QUIC is allowed"
  "QUIC is now allowed: starting over"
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

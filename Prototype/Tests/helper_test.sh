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
  on)  sleep 600 >/dev/null 2>&1 & echo $! > "$PIDF"; if [ -e "$QUIC" ]; then echo refused > "$QUICF"; else echo allowed > "$QUICF"; fi ;;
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
HELPER_SH="$HERE/../Helper/helper.sh"
bash "$T/helper.sh"

# What it must have decided, in this order.
expected=(
  "no network and the iPhone answers: turning on"
  "-- the link is busy"
  "-- the iPhone is gone"
  "iPhone stopped answering: turning off"
  "the link said"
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
  "the link said"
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
if diff <(sed -E 's/(-- [^:,]*).*/\1/; s/^(the link said):.*/\1/' "$T/said") <(sed -E 's/(-- [^:,]*).*/\1/' "$T/expected") > "$T/diff"; then
  echo "helper: ok (${#expected[@]} decisions as expected)"
else
  echo "helper: FAILED"; cat "$T/diff"; echo "--- it said:"; cat "$T/said"; exit 1
fi

# What the link said of itself goes in the log when the iPhone stops answering (the state file
# is gone or written over by the time anyone looks): read here off a state file as the link
# writes it, off one from a link before these numbers, and with none.
{ sed -n '/^link_said() {/,/^}/p' "$HELPER_SH"; } > "$T/said.sh"
now=$(date +%s)
echo "{\"active\":212,\"peak\":251,\"peakAt\":$((now - 40)),\"accepted\":$((now - 31)),\"acceptFailures\":57,\"acceptError\":24,\"fileLimit\":256,\"updated\":$((now - 3)).52}" > "$T/full.json"
echo "{\"active\":3,\"updated\":$((now - 1)).2,\"answered\":0}" > "$T/old.json"
fail=""
got=$(STATE="$T/full.json" bash -c ". '$T/said.sh'; link_said")
want="^212 sessions open, 251 at most \\(4[0-2] s ago\\); last took a client 3[1-3] s ago; 57 it couldn't take \\(errno 24\\); 256 open files allowed; state written [3-5] s ago\$"
[[ "$got" =~ $want ]] || fail="a full state reads: $got"
echo "{\"active\":0,\"peak\":0,\"peakAt\":0,\"accepted\":0,\"acceptFailures\":0,\"acceptError\":0,\"fileLimit\":10240,\"updated\":$((now - 2)).1}" > "$T/idle.json"
got=$(STATE="$T/idle.json" bash -c ". '$T/said.sh'; link_said")
want="^0 sessions open, 0 at most; last took a client never; 10240 open files allowed; state written [2-4] s ago\$"
[[ "$got" =~ $want ]] || fail="${fail:+$fail; }a link that has taken no client reads: $got"
got=$(STATE="$T/old.json" bash -c ". '$T/said.sh'; link_said")
want="^3 sessions open; state written [1-3] s ago\$"
[[ "$got" =~ $want ]] || fail="${fail:+$fail; }a state from before these numbers reads: $got"
got=$(STATE="$T/none.json" bash -c ". '$T/said.sh'; link_said")
[ "$got" = "no state file" ] || fail="${fail:+$fail; }no state file reads: $got"
if [ -z "$fail" ]; then echo "link said: ok"; else echo "link said: FAILED  $fail"; exit 1; fi

# Every line the helper writes is stamped ISO 8601 UTC, as the link and tun stamp theirs.
grep -Ev '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] helper: ' "$T/log" > "$T/unstamped" || true
[ -s "$T/unstamped" ] && { echo "helper: FAILED  lines without the stamp:"; cat "$T/unstamped"; exit 1; }

# The log is trimmed past 2 MB while sing-box, the link and launchd hold it open appending: what
# they write next lands at its new start, its last 512 KB are kept in .old, and both stay closed
# to other accounts.
L="$T/trim/nothering-tun.log"
mkdir -p "$T/trim"
{ sed -n '/^log() /p; /^guard_log() /p; /^trim_log() {/,/^}/p' "$HELPER_SH"; } > "$T/trim/fns.sh"
(
  LOG="$L"; . "$T/trim/fns.sh"
  exec 4>>"$LOG"                       # a writer that keeps it open, as sing-box does
  head -c 2200000 /dev/zero | tr "\0" x >&4; printf "\nlast line before\n" >&4
  trim_log
  echo "first line after" >&4
  exec 4>&-
)
size=$(stat -f %z "$L")
fail=""
[ "$size" -lt 4096 ] || fail="the log wasn't emptied ($size bytes)"
grep -q "log started over" "$L" || fail="it doesn't say it started over"
grep -q "^first line after$" "$L" || fail="a writer that held it open no longer lands in it"
[ "$(head -c 1 "$L")" = "[" ] || fail="a writer that held it open left a hole at its start"
[ "$(stat -f %z "$L.old")" -eq 524288 ] || fail=".old isn't its last 512 KB"
tail -n 1 "$L.old" | grep -q "^last line before$" || fail=".old doesn't end where the log did"
[ "$(stat -f %Lp "$L.old")" = 640 ] || fail=".old can be read by any account"
if [ -z "$fail" ]; then echo "log trim: ok"; else echo "log trim: FAILED  $fail"; exit 1; fi

# sing-box's lines: stamped, without colors, without the connections that merely ended, and
# started so that whoever ran tun isn't kept waiting by them.
F="$T/sb"; mkdir -p "$F"
cat > "$F/sing-box" <<'SB'
#!/bin/bash
e=$'\e'
echo "${e}[31mERROR${e}[0m [${e}[38;5;132m1269394804${e}[0m 397ms] connection: connection download closed: close tcp 172.19.0.1:58565->198.18.0.17:443: endpoint not connected"
echo "${e}[31mERROR${e}[0m [${e}[38;5;43m2206${e}[0m 3s] connection: open connection to example.com:443 using outbound/socks[phone]: context canceled"
echo "${e}[31mERROR${e}[0m [${e}[38;5;43m2207${e}[0m 1s] connection: open connection to example.com:443 using outbound/socks[phone]: EOF"
echo "${e}[31mERROR${e}[0m router: missing fakeip record, try enable \`experimental.cache_file\`" >&2
echo "${e}[31mERROR${e}[0m network: missing default interface"
exec sleep 30
SB
chmod +x "$F/sing-box"
{ echo 'shopt -s extglob'; sed -n '/^note() /p; /^sb_log() {/,/^}/p; /^start_sb() {/,/^}/p' "$HERE/../Helper/tun"; } > "$F/fns.sh"
started=$SECONDS
out=$(SB="$F/sing-box" LOG="$F/log" PIDF="$F/pid" bash -c ". '$F/fns.sh'; start_sb -c x.json; note 'on: ok'; echo done")
waited=$((SECONDS - started))
sleep 1
fail=""
[ "$out" = done ] && [ "$waited" -le 2 ] || fail="tun was kept waiting ${waited}s"
ps -o command= -p "$(cat "$F/pid")" | grep -q "^sleep 30" || fail="the pid file doesn't name sing-box"
kill "$(cat "$F/pid")" 2>/dev/null
grep -q $'\e' "$F/log" && fail="colors are left in"
grep -Eq "endpoint not connected|context canceled|: EOF" "$F/log" && fail="connections that merely ended are logged"
[ "$(grep -c 'sing-box: ERROR' "$F/log")" -eq 2 ] || fail="the real errors aren't both there"
grep -Ev '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z\] (sing-box|tun): ' "$F/log" | grep -q . && fail="a line isn't stamped"
if [ -z "$fail" ]; then echo "sing-box log: ok"; else echo "sing-box log: FAILED  $fail"; cat "$F/log"; exit 1; fi

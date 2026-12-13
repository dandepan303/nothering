#!/bin/bash
# Runs as root from a LaunchDaemon. Keeps the Nothering TUN on only while the Mac has no
# network of its own (no Wi-Fi or Ethernet address) and the iPhone's proxy answers through the
# link, which finds the iPhone over peer-to-peer Wi-Fi, or over the cable when it's plugged in.

DIR="$(cd "$(dirname "$0")" && pwd)"
TUN="$DIR/tun"
LINK="$DIR/nothering-p2p-link"
SECRET="$DIR/p2p-secret"
PORT=11081
PIDF="/var/run/nothering-tun.pid"
PAUSE="/Users/Shared/nothering-tun.auto-off"
LOG="/var/log/nothering-tun.log"
STATE="/var/run/nothering-link.json"
NOSTANDBY="/Users/Shared/nothering-link.standby-off"

log() { echo "[$(date '+%F %T')] helper: $*" >> "$LOG"; }

tun_running() { [ -f "$PIDF" ] && kill -0 "$(cat "$PIDF")" 2>/dev/null; }

# A Wi-Fi or Ethernet interface with a real address (self-assigned 169.254.x.x doesn't count).
real_network() {
  local i a
  for i in $(ifconfig -l); do
    case "$i" in
      en*)
        a=$(ipconfig getifaddr "$i" 2>/dev/null)
        case "$a" in "" | 169.254.*) ;; *) return 0 ;; esac
        ;;
    esac
  done
  return 1
}

# A SOCKS5 hello through the link: it only answers 05 00 once the iPhone's proxy has.
# No connection to the internet is made, so this uses no cellular data.
phone_answers() {
  (
    b=""
    exec 3<>"/dev/tcp/127.0.0.1/$PORT" || exit 1
    printf '\x05\x01\x00' >&3
    IFS= read -r -t 3 -n 1 b <&3
    [ "$b" = $'\x05' ]
  ) 2>/dev/null
}

# The link's Mac end. By default it runs all the time, so the iPhone is already in sight when the
# network drops: finding it from cold took up to 40 seconds. The price is the peer-to-peer radio
# staying busy while a Wi-Fi network is joined, measured as about 7 ms more average ping to the
# router; the "keep iPhone ready on Wi-Fi" setting turns that off.
# Anchored to the start of the command line, so only the link itself matches, never a
# command that merely mentions its path.
link_running() { pgrep -f "^$LINK --secret-file" >/dev/null; }
link_start() {
  [ -x "$LINK" ] && [ -f "$SECRET" ] || return 1
  link_running && return 0
  "$LINK" --secret-file "$SECRET" --port "$PORT" --state-file "$STATE" >> "$LOG" 2>&1 </dev/null &
  disown 2>/dev/null
  log "link: looking for the iPhone"
}
link_stop() {
  link_running || return 0
  pkill -f "^$LINK --secret-file"
  rm -f "$STATE"
  log "link: stopped"
}

log "started"
link_stop
ready=0     # polls in a row that the iPhone answered while the interface is off
missed=0    # polls in a row that it didn't while the interface is on
while :; do
  # Turned off (the menu bar switch, or tun auto off): don't use the iPhone, and stop looking for it.
  if [ -e "$PAUSE" ]; then
    if tun_running; then
      log "switched off: turning off"
      "$TUN" off >/dev/null 2>&1
    fi
    link_stop
    ready=0; missed=0
    sleep 3
    continue
  fi

  if real_network; then
    ready=0; missed=0
    # Staying ready on Wi-Fi is a setting: without it the link rests until the network drops.
    if [ -e "$NOSTANDBY" ]; then link_stop; else link_start; fi
    if tun_running; then
      log "Wi-Fi or Ethernet joined: turning off"
      "$TUN" off >/dev/null 2>&1
    fi
  elif tun_running; then
    link_start
    ready=0
    if phone_answers; then missed=0; else missed=$((missed + 1)); fi
    if [ "$missed" -ge 3 ]; then
      log "iPhone stopped answering: turning off"
      "$TUN" off >/dev/null 2>&1
      missed=0
    fi
  else
    link_start
    missed=0
    if phone_answers; then ready=$((ready + 1)); else ready=0; fi
    if [ "$ready" -ge 2 ]; then
      log "no network and the iPhone answers: turning on"
      "$TUN" on "$(stat -f %Su /dev/console)" >> "$LOG" 2>&1 || sleep 10
      ready=0
    fi
  fi
  sleep 3
done

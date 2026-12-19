#!/bin/bash
# Runs as root from a LaunchDaemon. Keeps the Nothering TUN on only while the Mac has no
# network of its own (no Wi-Fi or Ethernet address) and the iPhone's proxy answers through the
# link, which finds the iPhone over peer-to-peer Wi-Fi, or over the cable when it's plugged in.
# With "use the iPhone even on Wi-Fi" set, a network of its own doesn't count: the iPhone is used
# whenever it answers, and the Mac is back on that network the moment it doesn't.

DIR="$(cd "$(dirname "$0")" && pwd)"
TUN="$DIR/tun"
LINK="$DIR/nothering-p2p-link"
# The key file: the pairing's code, and on a Mac set up before pairing, the secret from then.
SECRET="$DIR/p2p-secret"
PORT=11081
PIDF="/var/run/nothering-tun.pid"
# The settings Nothering Link writes, in a folder only the person who set the helper up (and
# root) can write to: install.sh makes it, and moves there what was in /Users/Shared before.
CONF="/Library/Application Support/Nothering Link"
PAUSE="$CONF/nothering-tun.auto-off"
LOG="/var/log/nothering-tun.log"
STATE="/var/run/nothering-link.json"
NOSTANDBY="$CONF/nothering-link.standby-off"
PREFER="$CONF/nothering-tun.prefer-phone"
QUIC="$CONF/nothering-tun.no-quic"
QUICF="/var/run/nothering-tun.quic"
# How long the link gets to reach the iPhone again after the Mac wakes, in seconds.
WAKING=15

# Stamped as the link and tun stamp theirs: ISO 8601, UTC.
log() { echo "[$(date -u +%FT%TZ)] helper: $*" >> "$LOG"; }

# The log names every site visited: root and administrators may read it, nobody else.
guard_log() { chgrp admin "$@" 2>/dev/null; chmod 640 "$@" 2>/dev/null; }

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
    IFS= read -r -t 5 -n 1 b <&3
    [ "$b" = $'\x05' ]
  ) 2>/dev/null
}

# How many seconds ago the link last heard from the iPhone (it answered a connection, or sent
# something on one), as the link reports it. 9999 when it hasn't, or said its proxy was stopped.
heard_ago() {
  local at
  at=$(plutil -extract answered raw -o - "$STATE" 2>/dev/null) || { echo 9999; return; }
  at=${at%%.*}
  case "$at" in "" | 0 | *[!0-9]*) echo 9999 ;; *) echo $(($(date +%s) - at)) ;; esac
}

# What the link last said of itself in its state file, for the log: how full it is and got, when
# it last took a client off its local port, how many it couldn't take, and how old the file is.
# The file is written over every few seconds and removed when the link stops, so what it said
# when the iPhone stopped answering, or when the link was stopped, is kept here.
link_said() {
  local now active peak at dropped code limit said
  [ -s "$STATE" ] || { echo "no state file"; return; }
  now=$(date +%s)
  # A whole number from the state file, or nothing: a link from before a number doesn't say it.
  number() { local v; v=$(plutil -extract "$1" raw -o - "$STATE" 2>/dev/null) || return 0; v=${v%%.*}; case "$v" in "" | *[!0-9]*) ;; *) echo "$v" ;; esac; }
  ago() { local at; at=$(number "$1"); [ "${at:-0}" -gt 0 ] && echo "$((now - at)) s ago"; }
  active=$(number active); said="${active:-?} sessions open"
  peak=$(number peak)
  [ -n "$peak" ] && said="$said, $peak at most$(at=$(ago peakAt); echo "${at:+ ($at)}")"
  if [ -n "$(number accepted)" ]; then at=$(ago accepted); said="$said; last took a client ${at:-never}"; fi
  dropped=$(number acceptFailures); code=$(number acceptError)
  [ "${dropped:-0}" -gt 0 ] && said="$said; $dropped it couldn't take (errno ${code:-?})"
  limit=$(number fileLimit)
  [ -n "$limit" ] && said="$said; $limit open files allowed"
  at=$(ago updated)
  echo "$said; state written ${at:-at no time it says}"
}

# When the Mac last woke from sleep, in seconds since 1970, as the system says. A wake with the
# screen dark counts: the helper runs in those too. 0 when it hasn't slept since it started up.
woke_at() {
  local at
  at=$(sysctl -n kern.waketime 2>/dev/null | sed -n 's/^{ sec = \([0-9][0-9]*\),.*/\1/p')
  echo "${at:-0}"
}

# Past 2 MB the log's last 512 KB move to .old and it starts over. Emptied in place, not
# replaced: sing-box, the link and launchd keep it open, appending (O_APPEND, so their next line
# lands at the new start rather than past a hole). Prototype/Tests/helper_test.sh checks this.
trim_log() {
  local size
  size=$(stat -f %z "$LOG" 2>/dev/null || echo 0)
  [ "$size" -gt 2097152 ] || return 0
  tail -c 524288 "$LOG" > "$LOG.old" 2>/dev/null
  guard_log "$LOG.old"
  : > "$LOG"
  log "log started over (its last part is in $LOG.old)"
}

# The link's Mac end. By default it runs all the time, so the iPhone is already in sight when the
# network drops: finding it from cold took up to 40 seconds. The price is the peer-to-peer radio
# staying busy while a Wi-Fi network is joined, measured as about 7 ms more average ping to the
# router; the "keep iPhone ready on Wi-Fi" setting turns that off.
# Anchored to the start of the command line, so only the link itself matches, never a
# command that merely mentions its path.
link_running() { pgrep -f "^$LINK --secret-file" >/dev/null; }
link_start() {
  # Without a key there is no iPhone to look for: the Mac hasn't been paired yet.
  [ -x "$LINK" ] && [ -s "$SECRET" ] || return 1
  link_running && return 0
  "$LINK" --secret-file "$SECRET" --port "$PORT" --state-file "$STATE" >> "$LOG" 2>&1 </dev/null &
  disown 2>/dev/null
  log "link: looking for the iPhone"
}
link_stop() {
  link_running || return 0
  pkill -f "^$LINK --secret-file"
  log "link: stopped. It last said: $(link_said)"
  rm -f "$STATE"
}

# A Mac set up before pairing keeps the secret from then below its pairing, so that an iPhone
# still on the old build goes on working. Once the iPhone has answered to the pairing it is on
# the new build, which doesn't take the old secret any more, and the secret is dropped.
forget_old_secret() {
  local key
  key=$(plutil -extract key raw -o - "$STATE" 2>/dev/null) || return 0
  case "$key" in "" | old | *[!0-9a-f]*) return 0 ;; esac
  grep -q "^nothering-pair:1:$key:" "$SECRET" 2>/dev/null || return 0
  grep -Eqv '^(nothering-pair:.*)?$' "$SECRET" 2>/dev/null || return 0
  (
    umask 077
    grep '^nothering-pair:' "$SECRET" > "$SECRET.new" && mv -f "$SECRET.new" "$SECRET"
  ) && log "the iPhone answers to the pairing: the secret from before pairing is no longer kept"
}

touch "$LOG"; guard_log "$LOG" "$LOG.old"
log "started"
trim_log
link_stop
ready=0     # polls in a row that the iPhone answered while the interface is off
missed=0    # times in a row that it didn't while the interface is on
asked=0     # when it was last asked, in seconds since the helper started
woke=0      # the wake that was last said to be waited on
polls=0
while :; do
  polls=$((polls + 1))
  [ $((polls % 100)) -eq 0 ] && trim_log
  forget_old_secret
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

  if real_network && [ ! -e "$PREFER" ]; then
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
    # The QUIC setting is read when the interface comes up: a change means starting it over.
    if [ -e "$QUIC" ]; then quic=refused; else quic=allowed; fi
    if [ "$(cat "$QUICF" 2>/dev/null)" != "$quic" ]; then
      log "QUIC is now $quic: starting over"
      "$TUN" off >/dev/null 2>&1
      missed=0
      sleep 3
      continue
    fi
    # While traffic flows, the iPhone is plainly there: the link says when it last heard from it.
    # It is only asked (a connection of the helper's own) when that was a while ago, and every
    # 9 seconds regardless, since the iPhone's app takes a Mac that opens no new connection for
    # 15 seconds to have left. An unanswered ask counts against it only once nothing has come
    # from it for 12 seconds: a busy link answers a new connection late, and turning the
    # interface off for that cut every connection that was working.
    # Nor does it count while the Mac has only just woken. Every connection to the iPhone went
    # while it slept, the radio has to find the iPhone again, and the link, which drops what it
    # held and connects again, needs a moment for that: the interface used to go off two
    # seconds after the lid was opened, and come back on ten seconds later. What was missed
    # before the Mac slept says nothing either.
    if [ "$(heard_ago)" -le 6 ] && [ $((SECONDS - asked)) -lt 9 ]; then
      missed=0
    else
      asked=$SECONDS
      if phone_answers; then
        missed=0
      else
        at=$(woke_at)
        if [ $(($(date +%s) - at)) -lt "$WAKING" ]; then
          missed=0
          if [ "$at" != "$woke" ]; then
            woke=$at
            log "the Mac woke: the iPhone gets $WAKING seconds to answer again"
          fi
        elif [ "$(heard_ago)" -gt 12 ]; then
          missed=$((missed + 1))
        fi
      fi
    fi
    if [ "$missed" -ge 2 ]; then
      log "iPhone stopped answering: turning off"
      log "the link said: $(link_said)"
      "$TUN" off >/dev/null 2>&1
      missed=0
    fi
  else
    link_start
    missed=0
    if phone_answers; then ready=$((ready + 1)); else ready=0; fi
    if [ "$ready" -ge 2 ]; then
      if real_network; then
        log "the iPhone answers: turning on in place of Wi-Fi or Ethernet"
      else
        log "no network and the iPhone answers: turning on"
      fi
      # What tun says goes in the log stamped, as one line.
      out=$("$TUN" on "$(stat -f %Su /dev/console)" 2>&1); rc=$?
      [ -n "$out" ] && log "tun: ${out//$'\n'/; }"
      [ "$rc" -eq 0 ] || sleep 10
      ready=0
    fi
  fi
  sleep 3
done

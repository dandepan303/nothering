#!/bin/bash
# Checks the Mac side without an iPhone. Builds the link tool and a stand-in for the iPhone app
# (the same proxy and peer link, run on this Mac), pairs them as the apps do (a new key, read
# back from the code the Mac shows), then sends TCP, UDP and bursts of connections through them,
# ends streams from either side, cuts and silences the connections between them, plays a wake
# from sleep, restarts the stand-in's listener, and switches its proxy off: once with both ends
# multiplexing, once with the stand-in as an iPhone from before multiplexing and pairing, and
# once with the link told not to multiplex. Then the stand-in changes from the old build to the
# paired one under a link that keeps running. Last, what the system lists is played without an
# iPhone behind it (a service registered on a port nobody listens on), then the stand-in turns
# up afresh, and the Mac wakes: the iPhone must count as in sight only once it has answered,
# and the menu bar must say to open its app while it doesn't. Before all that: the UDP
# translation, the multiplexer and the pairing on their own, when the iPhone counts as in sight
# (SightChecks.swift), what the link's local port does with a client it can't take
# (ListenerChecks.swift), what the link does about a better path to the iPhone, after a sleep
# and when a connection comes to nothing (LinksChecks.swift), and what the helper and its
# scripts decide (helper_test.sh, pairing_test.sh, tun_test.sh).
#
#   Prototype/Tests/run.sh [first burst's size, 100 by default]
#
# The stand-in advertises a service type of its own and the link under test is told to look for
# that one, so neither meets a real iPhone or an installed link. Needs Xcode and python3.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
OUT="$HERE/../build/tests"
SERVICE="_nothering-tst._tcp"
PROXY_PORT=21080
LINK_PORT=21081
SWIFT=(swiftc -O -swift-version 5 -target arm64-apple-macos14.0)

mkdir -p "$OUT"
cd "$OUT"
echo "building…"
"${SWIFT[@]}" -parse-as-library -emit-module -emit-library -module-name ProxyCore -o libProxyCore.dylib "$ROOT"/ProxyCore/Sources/*.swift
# What the iPhone app and the link tool share: the pairing, the connection parameters and the multiplexer.
SHARED=("$ROOT/iOS/App/PeerPairing.swift" "$ROOT/iOS/App/PeerTransport.swift" "$ROOT/iOS/App/PeerMux.swift" "$ROOT/iOS/App/PeerMuxConnection.swift")
"${SWIFT[@]}" -I . -L . -lProxyCore -o fake-phone "$HERE/FakePhone/main.swift" "$ROOT/iOS/App/PeerLink.swift" "${SHARED[@]}"
# The link tool also takes the proxy's stream over a plain socket, for its local clients.
"${SWIFT[@]}" -o nothering-p2p-link "$ROOT"/Prototype/MacLink/*.swift "${SHARED[@]}" "$ROOT/ProxyCore/Sources/ByteStream.swift" "$ROOT/ProxyCore/Sources/SocketStream.swift"
"${SWIFT[@]}" -parse-as-library -o translation-checks "$HERE/TranslationChecks.swift" "$ROOT/Prototype/MacLink/DatagramTranslation.swift"
"${SWIFT[@]}" -parse-as-library -o mux-checks "$HERE/MuxChecks.swift" "$ROOT/iOS/App/PeerMux.swift"
"${SWIFT[@]}" -parse-as-library -o pairing-checks "$HERE/PairingChecks.swift" "$ROOT/iOS/App/PeerPairing.swift" "$ROOT/iOS/App/PeerTransport.swift"
"${SWIFT[@]}" -parse-as-library -o links-checks "$HERE/LinksChecks.swift" "$ROOT/Prototype/MacLink/PhoneLinks.swift" "${SHARED[@]}" "$ROOT/ProxyCore/Sources/ByteStream.swift"
"${SWIFT[@]}" -parse-as-library -o sight-checks "$HERE/SightChecks.swift" "$ROOT/Prototype/MacLink/Sight.swift"
"${SWIFT[@]}" -parse-as-library -o listener-checks "$HERE/ListenerChecks.swift" "$ROOT/Prototype/MacLink/LocalListener.swift"
# The menu bar app, as build-app.sh builds it, to look at what Pair iPhone… shows.
"${SWIFT[@]}" -parse-as-library -o nothering-link-app "$ROOT/Prototype/MacApp/Monitor.swift" "$ROOT/iOS/App/PeerPairing.swift"

./translation-checks
./mux-checks
./pairing-checks
./sight-checks
./listener-checks
./links-checks
"$HERE/helper_test.sh"
"$HERE/pairing_test.sh"
"$HERE/tun_test.sh"
# The app draws its pairing sheet for a pairing made up for this, which is then read off the
# picture as a camera would. Both files hold that key, which nothing else ever uses.
./nothering-link-app --render-pairing pairing-sheet.png > pairing-sheet-code
./pairing-checks --read-picture pairing-sheet.png pairing-sheet-code
rm -f pairing-sheet.png pairing-sheet-code

# Paired as the apps are: the Mac's side makes a key and writes it to its key file, and the
# stand-in reads the code the Mac would show. A Mac that was set up before pairing also still
# holds the secret from then, below the pairing, as Pair iPhone… leaves it.
rm -f pairing-code key key-with-old old-secret keys-in-use
PAIRING="$(./pairing-checks --pair pairing-code key)"
openssl rand -hex 32 > old-secret
cat key old-secret > key-with-old

PHONE=""; LINK=""; GHOST=""
trap 'kill $PHONE $LINK $GHOST 2>/dev/null || true' EXIT

start_phone() { # <log name> <flags…>
  local name="$1"; shift
  rm -f phone.json
  DYLD_LIBRARY_PATH=. ./fake-phone --service "$SERVICE" --port "$PROXY_PORT" --status-file "$OUT/phone.json" "$@" > "phone-$name.log" 2>&1 &
  PHONE=$!
  for _ in $(seq 1 50); do grep -q ready "phone-$name.log" 2>/dev/null && break; sleep 0.1; done
  grep -q ready "phone-$name.log" || { echo "the stand-in iPhone didn't start:"; cat "phone-$name.log"; exit 1; }
}

start_link() { # <log name> <key file> <flags…>
  local name="$1" keys="$2"; shift 2
  rm -f state.json
  # An unused connection is closed after 3 seconds here, not 30. Someone is taken to be at the
  # Mac, whatever this one is doing (the link asks the iPhone less readily while it sleeps), and
  # with ANSWER set a connection gets that many seconds to come up, not 10.
  env NOTHERING_P2P_SERVICE="$SERVICE" NOTHERING_P2P_IDLE=3 NOTHERING_P2P_ATTENDED=1 ${ANSWER:+NOTHERING_P2P_ANSWER=$ANSWER} \
    ./nothering-p2p-link --secret-file "$keys" --port "$LINK_PORT" --state-file "$OUT/state.json" "$@" 2> "link-$name.log" &
  LINK=$!
  for _ in $(seq 1 50); do [ -s state.json ] && break; sleep 0.1; done
}

stop() { # <pid variable>
  local pid="${!1}"
  [ -n "$pid" ] || return 0
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  eval "$1=''"
}

# One round of the checks. The last word is the key the iPhone is expected to answer to.
round() { # <mode> <phone flags> <key file> <link flags> <key>
  local mode="$1" failed=0
  # shellcheck disable=SC2086
  start_phone "$mode" $2
  # shellcheck disable=SC2086
  start_link "$mode" "$3" $4
  python3 "$HERE/link_test.py" "$LINK_PORT" "$OUT/state.json" "$PHONE" "$BURST" "$mode" "$OUT/phone.json" "$5" "$LINK" || failed=1
  stop PHONE; stop LINK
  return $failed
}

BURST="${1:-100}"
FAILED=0
# Both ends multiplex, and are paired.
round multiplexed "--pairing-file pairing-code" key "" "$PAIRING" || FAILED=1
# An iPhone still on the build from before multiplexing and pairing, and a Mac that has been
# paired already: the link has to fall back to the old secret, and to a connection per session.
round old-iphone "--old-secret-file old-secret --no-multiplexing" key-with-old "" old || FAILED=1
# A paired Mac told not to multiplex, which the iPhone serves as it serves a Mac from before it.
round no-multiplexing "--pairing-file pairing-code" key "--no-multiplexing" "$PAIRING" || FAILED=1

# A Mac from before pairing is paired, and then the iPhone's app is updated and paired, all while
# the link keeps running: the link has to take the new key without dropping anything, go on
# with the old secret while the iPhone is on the old build, and then move to the pairing, and
# to multiplexing, by itself.
echo "-- a Mac and an iPhone from before pairing are paired, the Mac first"
cp old-secret keys-in-use
start_phone before "--old-secret-file" old-secret "--no-multiplexing"
start_link transition keys-in-use
python3 "$HERE/brief_check.py" "$LINK_PORT" "$OUT/state.json" old 0 || FAILED=1
# What pair.sh does: the pairing goes above the old secret, and the link is told.
cat key old-secret > keys-in-use
kill -HUP "$LINK"
sleep 1
grep -q "the key file changed. keys: $PAIRING, then old" link-transition.log || { echo "FAILED  the link reads its key file again when told"; FAILED=1; }
python3 "$HERE/brief_check.py" "$LINK_PORT" "$OUT/state.json" old 0 || FAILED=1
stop PHONE
start_phone after "--pairing-file" pairing-code
python3 "$HERE/brief_check.py" "$LINK_PORT" "$OUT/state.json" "$PAIRING" 1 || FAILED=1
# And the other way, for an iPhone put back on the old build.
stop PHONE
start_phone back "--old-secret-file" old-secret "--no-multiplexing"
python3 "$HERE/brief_check.py" "$LINK_PORT" "$OUT/state.json" old 0 || FAILED=1
kill -0 "$LINK" 2>/dev/null || { echo "FAILED  the link ran through all of it"; FAILED=1; }
stop PHONE; stop LINK
rm -f keys-in-use

# What happened on Dec 19: the Mac woke, and the system listed the iPhone's listener as it had
# been before the sleep, on a port that was gone. The listing is played here by a registration
# with nothing behind it, which advertises this Mac's pairing as the iPhone does.
echo "-- an iPhone that is listed and doesn't answer, then turns up afresh, and a wake"
ANSWER=2 start_link stale key
dns-sd -R "Listed And Gone" "$SERVICE" local 21099 "keys=$PAIRING" > ghost.log 2>&1 &
GHOST=$!
python3 "$HERE/stale_check.py" listed "$LINK_PORT" "$OUT/state.json" "$OUT/link-stale.log" || FAILED=1
# What the menu bar app says of that state, with no network and on Wi-Fi.
said="$(./nothering-link-app --describe state.json none | head -1)"
[ "$said" = "Open Nothering P2P on your iPhone" ] || { echo "FAILED  with no network, the menu bar says to open the app on the iPhone ($said)"; FAILED=1; }
said="$(./nothering-link-app --describe state.json wifi | head -1)"
[ "$said" = "Standing by · iPhone not answering" ] || { echo "FAILED  on Wi-Fi, the menu bar says the iPhone isn't answering ($said)"; FAILED=1; }
stop GHOST
# The system has had its say about what it remembered by the time the iPhone is back.
sleep 3.5
start_phone afresh "--pairing-file" pairing-code
python3 "$HERE/stale_check.py" afresh "$LINK_PORT" "$OUT/state.json" "$OUT/link-stale.log" || FAILED=1
said="$(./nothering-link-app --describe state.json none | head -1)"
[ "$said" = "Connecting to iPhone…" ] || { echo "FAILED  once it answers, the menu bar says the Mac is connecting ($said)"; FAILED=1; }
python3 "$HERE/stale_check.py" woke "$LINK_PORT" "$OUT/state.json" "$OUT/link-stale.log" "$LINK" || FAILED=1
stop PHONE; stop LINK

[ "$FAILED" -eq 0 ] && echo "all rounds: ok" || { echo "some checks FAILED"; exit 1; }

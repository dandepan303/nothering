#!/bin/bash
# Checks the Mac side without an iPhone. Builds the link tool and a stand-in for the iPhone app
# (the same proxy and peer link, run on this Mac), then sends TCP, UDP and bursts of connections
# through them, ends streams from either side, restarts the stand-in's listener, and switches its
# proxy off. Before that: the UDP translation, and what the helper decides (helper_test.sh).
#
#   Prototype/Tests/run.sh [burst size, 100 by default]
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
# What the iPhone app and the link tool share: the connection parameters and the multiplexer.
SHARED=("$ROOT/iOS/App/PeerTransport.swift" "$ROOT/iOS/App/PeerMux.swift" "$ROOT/iOS/App/PeerMuxConnection.swift")
"${SWIFT[@]}" -I . -L . -lProxyCore -o fake-phone "$HERE/FakePhone/main.swift" "$ROOT/iOS/App/PeerLink.swift" "${SHARED[@]}"
"${SWIFT[@]}" -o nothering-p2p-link "$ROOT"/Prototype/MacLink/*.swift "${SHARED[@]}"
"${SWIFT[@]}" -parse-as-library -o translation-checks "$HERE/TranslationChecks.swift" "$ROOT/Prototype/MacLink/DatagramTranslation.swift"
"${SWIFT[@]}" -parse-as-library -o mux-checks "$HERE/MuxChecks.swift" "$ROOT/iOS/App/PeerMux.swift"

./translation-checks
./mux-checks
"$HERE/helper_test.sh"

openssl rand -hex 32 > secret
rm -f state.json
PHONE=""; LINK=""
trap 'kill $PHONE $LINK 2>/dev/null || true' EXIT

DYLD_LIBRARY_PATH=. ./fake-phone --secret-file secret --service "$SERVICE" --port "$PROXY_PORT" > phone.log 2>&1 &
PHONE=$!
for _ in $(seq 1 50); do grep -q ready phone.log 2>/dev/null && break; sleep 0.1; done
grep -q ready phone.log || { echo "the stand-in iPhone didn't start:"; cat phone.log; exit 1; }

NOTHERING_P2P_SERVICE="$SERVICE" ./nothering-p2p-link --secret-file secret --port "$LINK_PORT" --state-file "$OUT/state.json" 2> link.log &
LINK=$!
for _ in $(seq 1 50); do [ -s state.json ] && break; sleep 0.1; done

python3 "$HERE/link_test.py" "$LINK_PORT" "$OUT/state.json" "$PHONE" "${1:-100}"

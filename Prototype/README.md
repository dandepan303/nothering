# Wireless link prototype (issue #66)

A working prototype of a third way for the Mac to reach the iPhone's proxy: peer-to-peer Wi-Fi
(AWDL), with no cable and no Personal Hotspot. It is here to be read and tried, not merged as it is.

## What changed

**iPhone app** (`iOS/App`, and one addition to `ProxyCore`)

- `PeerTransport.swift`: the Bonjour service type and the connection parameters (TCP + TLS with a
  pre-shared key, `includePeerToPeer`, keepalive that drops a vanished peer in about 20 seconds).
  The listener stays off the cellular interface.
- `PeerLink.swift`: an `NWListener` advertising the service, handing each peer connection to the
  proxy.
- `ProxyServer.serve(_:link:)` (`ProxyCore`): serves a connection accepted elsewhere as it serves
  a client of its own. Before this, each peer connection was piped to the proxy's port on
  loopback, which cost the iPhone two more sockets and a copy of every byte per connection.
- `WholeStream` (`ProxyCore`): such a connection ends whole. See "The end of a stream" below.
- `ProxyController.swift`: starts and stops `PeerLink` with the proxy. A peer connection carried
  by the cable of a plugged-in iPhone counts as USB, and one carried by the radio counts the Mac
  as present; starts the proxy with the app unless it was stopped by hand. Whether the proxy
  stays on after the last Mac leaves is the opt-in "Keep running without a Mac" setting, merged
  in from the `keep-proxy-running` branch (off by default, as upstream behaves today).
- `ContentView.swift`: a "Mac connected wirelessly" label.
- `Project.swift`: `NSBonjourServices`, and team, bundle prefix and display name from the
  environment, so a fork builds under its own IDs.

**Mac** (`Prototype/MacLink`)

A standalone command-line tool, because rebuilding the system extension needs a paid developer
account. It browses for the service, connects with the same parameters, and serves the iPhone's
proxy on a local SOCKS5 port. In Nothering proper this would be a transport in `PhoneLink` next
to USB and hotspot.

- `main.swift`: finding the iPhone, the local port, and the state file.
- `Session.swift`: one client and its connection to the iPhone. TCP `CONNECT` is passed straight
  on; `UDP ASSOCIATE` is translated to the proxy's framed-UDP command (`0x83`), with a limit on
  how much may wait to be sent. It also decides what the end of a stream means (below).
- `DatagramTranslation.swift`: that translation, on its own so it can be checked.
- `PhoneWatch.swift`: the proxy's event stream (`0x84`), kept open while the link is in use, so
  the Mac knows at once when the proxy is stopped on the iPhone.

The state file says, about once a second, whether the iPhone is in sight, what carries the link,
when the iPhone was last heard from (`answered`), how many connections are open and how many of
those it hasn't answered yet (`pending`).

## Trying it

The pre-shared key is compiled into the iPhone app from `iOS/App/PeerSecret.swift`, which is not
committed. Generate one, and give the Mac tool the same value:

```sh
openssl rand -hex 32 > secret
printf 'enum PeerSecret {\n  static let value = "%s"\n}\n' "$(cat secret)" > iOS/App/PeerSecret.swift

TUIST_TEAM_ID=<your team> TUIST_BUNDLE_PREFIX=<your.prefix> TUIST_DISPLAY_NAME="Nothering P2P" tuist generate
# build and run the NotheringiOS scheme on an iPhone, then on the Mac:

swiftc -O -swift-version 5 -o nothering-p2p-link Prototype/MacLink/*.swift iOS/App/PeerTransport.swift
./nothering-p2p-link --secret-file secret --port 11081
curl --socks5-hostname 127.0.0.1:11081 https://ipinfo.io/org
```

`--wireless-only` keeps the link off the cable's own network interface, to test the radio while
the iPhone is plugged in.

Without a developer account that stays signed in to Xcode, `Prototype/build-ios.sh secret` builds
the iPhone app as an unsigned `.ipa` for a tool that signs and installs it (Sideloadly, AltStore).

## The end of a stream

The connection between the Mac and the iPhone is TLS, and Network.framework doesn't end a TLS
connection one way only: an end sent on it (`isComplete` with the final message) never arrives.
USB and the hotspot are plain TCP, where it does. Passed on as on those, neither side of the
wireless link ever learned that the other had finished, so every connection that ended normally
stayed open on the Mac and on the iPhone until one of them was restarted: over a hundred within
minutes of ordinary use, each one making every new connection slower to set up.

So an end closes the whole connection instead. When the far server ends, the iPhone sends what
is left and closes; the Mac tells the client and closes its side. When the client ends, the Mac
can't say so: it lets through what the iPhone is still sending, and closes once the iPhone has
been quiet for 2 seconds. A client that finishes sending and only then expects an answer doesn't
get one. Saying "end" inside the stream would fix that, and is the first step to multiplexing.

## Checking it without an iPhone

```sh
Prototype/Tests/run.sh
```

builds the link tool and a stand-in for the iPhone app (the same proxy and peer link, run on the
Mac under a service type of its own, so it never meets a real iPhone or an installed link), and
sends TCP, UDP and bursts of connections through them, ends streams from either side, restarts
the stand-in's listener, and switches its proxy off. It also runs `Tests/helper_test.sh`, which
plays a script of networks coming and going at `helper.sh` and checks what it decides.

## The whole Mac side as one app

The link tool only gives a SOCKS5 port. To send the whole Mac through the iPhone, and to switch by
itself, the rest of `Prototype/` wraps it:

- `Helper/`: `helper.sh` runs as root from a LaunchDaemon. It keeps the link tool running, and when
  the Mac has no Wi-Fi or Ethernet address and the iPhone answers, it brings up a sing-box TUN
  (`config.json`: a TUN inbound with a SOCKS outbound to the tool's port; private and multicast
  addresses are refused rather than sent to the iPhone) and publishes a network service so macOS
  sees a network (see #67 for why that is needed). While the interface is on, it goes by when the
  link last heard from the iPhone, and turns the interface off only once nothing has come from it
  for 12 seconds and it doesn't answer when asked. `tun` does the switching;
  `install.sh` and `uninstall.sh` put the helper in `/usr/local/libexec/nothering-tun` and take it out.
- `MacApp/Monitor.swift`: "Nothering Link", a menu bar app that shows which link carries the Mac's
  traffic, holds the settings, and sets the helper up. Two of the settings: "Use iPhone even on
  Wi-Fi" (for a network that is slow or has no internet; the Mac is back on it the moment the
  iPhone stops answering), and "Web over TCP only", off by default, which refuses QUIC so browsers
  fall back to TCP connections (`Helper/no-quic.json`, added to sing-box's configuration).
- `build-app.sh` builds `Nothering Link.app` with all of the above inside it, sing-box and the
  pairing secret included, so the one app is everything a Mac needs:

```sh
Prototype/build-app.sh secret            # needs Xcode; writes Prototype/build/Nothering Link.app
```

Open the app and choose Set Up (it asks for an administrator password once). The app is signed ad
hoc, so on a Mac it was sent to, macOS blocks the first open until it is allowed under Privacy &
Security. The secret inside it pairs with one iPhone: don't pass the app on.

## What is known

Tested on an iPhone 17 Pro and macOS 27.2.1.

- Works with the iPhone unplugged and locked, for TCP and UDP.
- The Mac's Wi-Fi has to be on. It doesn't have to be off its own network: with the Mac joined to
  Wi-Fi and the iPhone's Wi-Fi not joined, the radio carried 36 to 55 Mbps and bursts of 150
  connections, while the Mac's own Wi-Fi went from 68 to 61 Mbps and its ping to the router from
  15 to 17 ms during a download. That is what "Use iPhone even on Wi-Fi" relies on.
- With the iPhone plugged in, the link takes the cable unless "Connect iPhone via" says Wireless.
- Finding the iPhone from cold took up to about 40 seconds. Browsing all the time avoids that;
  with a Wi-Fi network joined it cost about 7 ms of average ping to the router.
- While the iPhone is plugged in, Bonjour reaches it over the cable's network interface, not
  AWDL, unless wired interfaces are prohibited.
- A DNS cache flush on the Mac makes the browse result vanish for a second or so. The tool keeps
  the last endpoint usable for 20 seconds.
- Throughput: cable and wireless measured back to back gave the same 4 to 8 Mbps, on a cellular
  connection that the iPhone's own speed test put at 9.5 Mbps. The link's ceiling on a faster
  connection is not measured.
- A new connection costs about 40 ms over the radio (the TLS handshake).
- Bursts are the weak point. Every proxied connection is its own lookup, TCP connection and TLS
  handshake, and in the system log of a day's use the link brought up 15 to 45 of them a second.
  An app that opens 150 at once (or every app reconnecting after the Mac wakes) queues for
  seconds. The helper used to take that for the iPhone being gone: its own check waited in the
  same queue, missed three times, and it turned the interface off, which cut every working
  connection and made every app reconnect at once. That loop is what the change to the helper's
  check above removes; the queue itself is still there.
- QUIC works through the iPhone (HTTP/3 seen end to end). Refusing it is not measured to be
  faster, and a browser that remembered a site as HTTP/3 waited 9 seconds on its first visit
  before falling back, so the setting is off by default.
- With both ends on this branch, 150 connections at once complete in about 1.4 seconds and none
  stays open afterwards; a 4 MB download ran at 30 to 60 Mbps with the iPhone reached over a
  Wi-Fi network both were on.
- More than 128 connections to the link's local port in the same instant are refused by the
  system (the listen queue is full) before the link sees them. The clients retry.

## What is not done

- Multiplexing. Carrying every proxied connection as a stream inside a few long-lived connections
  to the iPhone would take the lookup and the handshake out of each one, and with them the queue
  that bursts build up.
- Pairing. The key is compiled in for one Mac.
- Handling a denied local network permission.
- Any test of what iOS does to the listener after long lock times, suspension, or termination.

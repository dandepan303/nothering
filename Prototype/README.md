# Wireless link prototype (issue #66)

A working prototype of a third way for the Mac to reach the iPhone's proxy: peer-to-peer Wi-Fi
(AWDL), with no cable and no Personal Hotspot. It is here to be read and tried, not merged as it is.

## What changed

**iPhone app** (`iOS/App`, and one addition to `ProxyCore`)

- `PeerTransport.swift`: the Bonjour service type and the connection parameters (TCP + TLS with a
  pre-shared key, `includePeerToPeer`, keepalive that drops a vanished peer in about 20 seconds).
  The listener stays off the cellular interface.
- `PeerLink.swift`: an `NWListener` advertising the service. It reads the greeting that opens
  each connection: a Mac that offers multiplexing gets a multiplexed connection, whose streams
  are handed to the proxy one by one; any other gets its connection handed over as one session.
- `PeerMux.swift`, `PeerMuxConnection.swift`: the multiplexer (see "Multiplexing" below), and the
  few lines that put it on a connection. The Mac tool compiles the same files.
- `ProxyServer.serve(_:link:)` (`ProxyCore`): serves a client accepted elsewhere as it serves one
  of its own: any `ByteStream`, which is what a stream inside a multiplexed connection is to it.
  `serve(whole:alreadyRead:link:)` takes a connection that isn't multiplexed, with the greeting
  its accepter read put back in front. Before this, each peer connection was piped to the proxy's
  port on loopback, which cost the iPhone two more sockets and a copy of every byte per connection.
- `WholeStream` (`ProxyCore`): a connection that isn't multiplexed ends whole. See "The end of a
  stream" below.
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

- `main.swift`: finding the iPhone, and the state file.
- `PhoneLinks.swift`: the connections to the iPhone. With an iPhone that multiplexes, up to four
  that stay open and carry every session as a stream; with one that doesn't, one per session.
- `Session.swift`: one client and its stream (or connection) to the iPhone. TCP `CONNECT` is
  passed straight on; `UDP ASSOCIATE` is translated to the proxy's framed-UDP command (`0x83`),
  with a limit on how much may wait to be sent. It also decides what the end of a stream means
  (below).
- `LocalListener.swift`: the local SOCKS5 port, as a plain socket that accepts every waiting
  client at once. Each client is the proxy's own `SocketStream`, compiled into the tool.
- `DatagramTranslation.swift`: that translation, on its own so it can be checked.
- `PhoneWatch.swift`: the proxy's event stream (`0x84`), kept open while the link is in use, so
  the Mac knows at once when the proxy is stopped on the iPhone.

The state file says, about once a second, whether the iPhone is in sight, what carries the link,
when the iPhone was last heard from (`answered`), how many sessions are open (`active`) and how
many of those it hasn't answered yet (`pending`), whether the link is multiplexed, and how many
connections to the iPhone are shared (`links`) and how many streams they carry (`streams`).

## Trying it

The pre-shared key is compiled into the iPhone app from `iOS/App/PeerSecret.swift`, which is not
committed. Generate one, and give the Mac tool the same value:

```sh
openssl rand -hex 32 > secret
printf 'enum PeerSecret {\n  static let value = "%s"\n}\n' "$(cat secret)" > iOS/App/PeerSecret.swift

TUIST_TEAM_ID=<your team> TUIST_BUNDLE_PREFIX=<your.prefix> TUIST_DISPLAY_NAME="Nothering P2P" tuist generate
# build and run the NotheringiOS scheme on an iPhone, then on the Mac:

swiftc -O -swift-version 5 -o nothering-p2p-link Prototype/MacLink/*.swift \
  iOS/App/PeerTransport.swift iOS/App/PeerMux.swift iOS/App/PeerMuxConnection.swift \
  ProxyCore/Sources/ByteStream.swift ProxyCore/Sources/SocketStream.swift
./nothering-p2p-link --secret-file secret --port 11081
curl --socks5-hostname 127.0.0.1:11081 https://ipinfo.io/org
```

`--wireless-only` keeps the link off the cable's own network interface, to test the radio while
the iPhone is plugged in. `--no-multiplexing` goes back to a connection for every session; for an
installed link, the file `/Users/Shared/nothering-link.no-mux` does the same (`touch` it, and the
link restarts without multiplexing; remove it, and it is back).

Without a developer account that stays signed in to Xcode, `Prototype/build-ios.sh secret` builds
the iPhone app as an unsigned `.ipa` for a tool that signs and installs it (Sideloadly, AltStore).

## Multiplexing

Every proxied connection used to be its own connection from the Mac to the iPhone: a Bonjour
lookup, a TCP connection and a TLS handshake each, about 40 ms over the radio, and what made
bursts queue. Now they are streams inside a few connections that stay open.

- **Negotiation.** A Mac that multiplexes opens a connection with a SOCKS5 greeting that offers
  two methods, `0x00` and `0x80`. An iPhone that multiplexes answers `05 80`, and the connection
  carries frames from then on. An iPhone from before answers `05 00` as it always did, and the
  connection is one session, as before. A Mac from before offers only `0x00`, and the iPhone
  serves its connection as one session. So either end can be updated first, and the Mac follows
  whatever the iPhone answers, connection by connection, with nothing to restart.
- **Frames.** A kind (1 byte), a stream ID (UInt32, big-endian), a length (UInt16, big-endian)
  and the payload. Kinds: `open` (1), `data` (2), `end` (3: this side has finished sending),
  `reset` (4: the stream is gone both ways) and `window` (5: credit). The Mac opens streams and
  chooses the IDs, which only go up. A frame of an unknown kind is skipped; one that breaks the
  rules (a window frame of the wrong length, data past the window, an ID used twice) ends the
  connection.
- **Inside a stream** is the SOCKS5 conversation that used to fill a connection: greeting,
  request, data. `CONNECT`, framed UDP (`0x83`) and the event stream (`0x84`) are unchanged.
- **Flow control.** Each stream starts with 256 KB of credit each way, and gets more as its
  reader takes data (in steps of 64 KB). A writer without credit waits. A stream nobody reads
  therefore holds 256 KB at most, on either end, and doesn't hold up the streams beside it.
- **Connections.** The Mac keeps up to 4. A new stream goes to the one with the fewest; once
  that one carries 8, another is opened. One without a stream for 30 seconds is closed, so an
  unused link keeps the radio no busier than before. One that fails resets its streams, and
  the next session opens a new one. One the iPhone has gone silent on (a session's greeting
  unanswered for 10 seconds, and nothing else arriving) is dropped rather than waited on. One
  that the system says has a better path (the cable, once it is plugged in) is given up when
  its streams have ended.
- **Presence.** The iPhone's app takes a Mac for gone when no new connection came for 15 seconds.
  With connections that stay open, each new stream counts as one did: over the radio as the
  wireless Mac, over the cable as a USB client. The helper's check every 9 seconds is a session
  like any other, so it still keeps the proxy on.

`PeerMux` knows no network: bytes go in through `receive` and come out of a closure, so
`Tests/MuxChecks.swift` wires two of them back to back in memory.

### Figures

A burst is that many clients at once, each connecting through the link, sending a line and
reading the answer. On this Mac, against the stand-in for the iPhone (so no radio and no cellular
network: what is measured is the link's own overhead):

| Burst | A connection each (before) | Multiplexed |
| --- | --- | --- |
| 100 | 0.4 to 0.7 s | 0.04 to 0.07 s |
| 150 | 0.7 to 1.1 s | 0.05 to 0.07 s |
| 500 | 228 of them got through | 0.2 to 0.3 s |
| 1000 | 228 of them got through | 0.7 to 1.0 s |

(Over five runs of `Tests/run.sh`.) While a burst of 1000 was open, the link reported 4
connections and about 900 streams, and afterwards none, on either side.

Without multiplexing, more than about 230 at once fail outright: each is a connection to the
iPhone's listener, which holds 128 that haven't been accepted. Against the real iPhone, still on
the build from before multiplexing, the new Mac side falls back as intended: 150 at once over
the radio took 1.4 seconds, as they did before, and none stayed open. Multiplexing itself has
not run on a real iPhone yet (see "What is not verified").

## The end of a stream

A stream inside a multiplexed connection ends one way, as a TCP connection does: an `end` frame
says "this side has finished sending", and the other side can still answer. A client that
finishes sending and only then expects its answer gets it.

A connection that isn't multiplexed (either end from before multiplexing) can't do that. It is
TLS, and Network.framework doesn't end a TLS connection one way only: an end sent on it
(`isComplete` with the final message) never arrives. USB and the hotspot are plain TCP, where it
does. Passed on as on those, neither side of the wireless link ever learned that the other had
finished, so every connection that ended normally stayed open on the Mac and on the iPhone until
one of them was restarted: over a hundred within minutes of ordinary use, each one making every
new connection slower to set up.

So there, an end closes the whole connection. When the far server ends, the iPhone sends what
is left and closes; the Mac tells the client and closes its side. When the client ends, the Mac
can't say so: it lets through what the iPhone is still sending, and closes once the iPhone has
been quiet for 2 seconds. A client that finishes sending and only then expects an answer doesn't
get one.

## Checking it without an iPhone

```sh
Prototype/Tests/run.sh
```

builds the link tool and a stand-in for the iPhone app (the same proxy and peer link, run on the
Mac under a service type of its own, so it never meets a real iPhone or an installed link), and
sends TCP, UDP and bursts of up to 1000 connections through them, 8 MB each way past a reader that
stalls, ends streams from either side, cuts the connections between them mid-burst, stops the
stand-in answering, restarts its listener, and switches its proxy off. It does that three times:
with both ends multiplexing, with the stand-in answering as an iPhone from before multiplexing,
and with the link greeting as a Mac from before it. Before that it runs the multiplexer's own
checks (`Tests/MuxChecks.swift`), the UDP translation's, and `Tests/helper_test.sh`, which plays a
script of networks coming and going at `helper.sh` and checks what it decides.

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
- A new connection costs about 40 ms over the radio (the TLS handshake). Multiplexed, a session
  no longer pays it.
- Bursts were the weak point. Every proxied connection was its own lookup, TCP connection and TLS
  handshake, and in the system log of a day's use the link brought up 15 to 45 of them a second.
  An app that opens 150 at once (or every app reconnecting after the Mac wakes) queued for
  seconds. The helper used to take that for the iPhone being gone: its own check waited in the
  same queue, missed three times, and it turned the interface off, which cut every working
  connection and made every app reconnect at once. The change to the helper's check above removed
  that loop; multiplexing is meant to remove the queue (see "Figures" for how far that is
  measured).
- QUIC works through the iPhone (HTTP/3 seen end to end). Refusing it is not measured to be
  faster, and a browser that remembered a site as HTTP/3 waited 9 seconds on its first visit
  before falling back, so the setting is off by default.
- Without multiplexing (both ends on the build before it), 150 connections at once complete in
  about 1.4 seconds and none stays open afterwards; a 4 MB download ran at 30 to 60 Mbps with the
  iPhone reached over a Wi-Fi network both were on.
- More than 128 connections to the link's local port in the same instant used to be refused by
  the system (the listen queue was full) before the link saw them. The link now accepts on a
  plain socket, on a queue of its own, and 1000 in the same instant got through.

## What is not verified

- Multiplexing on a real iPhone. Both ends of it have only met on this Mac, where the stand-in
  runs the iPhone's own `PeerLink`, `PeerMux` and `ProxyServer`, over loopback. Over the radio:
  how bursts, long downloads and UDP behave with streams sharing a connection that loses packets,
  and whether four connections is the right number.
- Giving up a connection for a better path (the cable being plugged in while the link is on the
  radio): it relies on Network.framework reporting one, which nothing here could provoke.
- A Mac counted as present by its streams over the radio. The stand-in is reached over loopback,
  which it takes for the cable, so what is checked is the cable's case: a greeting alone, on a
  connection that was already open, counts as a new USB client. On a real iPhone, with "Keep
  running without a Mac" off, the proxy has to stay on through the helper's check every 9 seconds.

## What is not done

- Pairing. The key is compiled in for one Mac.
- Handling a denied local network permission.
- Any test of what iOS does to the listener after long lock times, suspension, or termination.

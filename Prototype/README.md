# Wireless link prototype (issue #66)

A working prototype of a third way for the Mac to reach the iPhone's proxy: peer-to-peer Wi-Fi
(AWDL), with no cable and no Personal Hotspot. It is here to be read and tried, not merged as it is.

## What changed

**iPhone app** (`iOS/App`, and one addition to `ProxyCore`)

- `PeerTransport.swift`: the Bonjour service type and the connection parameters (TCP + TLS with a
  pre-shared key, `includePeerToPeer`, keepalive that drops a vanished peer in about 20 seconds).
  The listener stays off the cellular interface.
- `PeerPairing.swift`, `PairingStore.swift`, `PairingView.swift`: the key a Mac and an iPhone
  share (see "Pairing" below), where the iPhone keeps it (the Keychain), and "Pair with a Mac",
  which scans it off the Mac's screen.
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
- `ContentView.swift`: a "Mac connected wirelessly" label, and the pairing ("Pair with a Mac",
  "Forget This Mac").
- `Project.swift`: `NSBonjourServices`, the camera's usage description, and team, bundle prefix
  and display name from the environment, so a fork builds under its own IDs.

**Mac** (`Prototype/MacLink`)

A standalone command-line tool, because rebuilding the system extension needs a paid developer
account. It browses for the service, connects with the same parameters, and serves the iPhone's
proxy on a local SOCKS5 port. In Nothering proper this would be a transport in `PhoneLink` next
to USB and hotspot.

- `main.swift`: finding the iPhone, the state file, and starting over after the Mac has slept.
- `PhoneLinks.swift`: the connections to the iPhone. With an iPhone that multiplexes, up to four
  that stay open and carry every session as a stream; with one that doesn't, one per session.
  Also when they move from the radio to the cable (see "A better path, and waking" below).
- `Session.swift`: one client and its stream (or connection) to the iPhone. TCP `CONNECT` is
  passed straight on; `UDP ASSOCIATE` is translated to the proxy's framed-UDP command (`0x83`),
  with a limit on how much may wait to be sent. It also decides what the end of a stream means
  (below).
- `LocalListener.swift`: the local SOCKS5 port, as a plain socket that accepts every waiting
  client at once. Each client is the proxy's own `SocketStream`, compiled into the tool. A
  client that can't be taken (no file descriptor left for it) is dropped by the system, which
  the link now says in the log.
- `Sight.swift`: whether the iPhone counts as in sight, which takes more than its being listed
  (see "In sight" below).
- `DatagramTranslation.swift`: that translation, on its own so it can be checked.
- `PhoneWatch.swift`: the proxy's event stream (`0x84`), kept open while the link is in use, so
  the Mac knows at once when the proxy is stopped on the iPhone. It is a session like any other.

The state file (written within a second of a change, and every 10 seconds regardless) says whether an iPhone of this Mac's is in sight
(`inSight`: listed, and the last word from it was an answer), whether the system lists one at
all (`listed`) and how many connections to it in a row have come to nothing (`unanswered`), what
carries the link, when the iPhone was last heard from (`answered`), how many sessions are open
(`active`) and how many of those it hasn't answered yet (`pending`), whether the link is
multiplexed, how many connections to the iPhone are shared (`links`) and how many streams they
carry (`streams`), which key the iPhone answered to (`key`: a pairing's ID, or `old`), and how
many iPhones are in sight that are paired with some other Mac (`strangers`). And what tells
afterwards how a stall went: the most sessions that were open at once and when (`peak`,
`peakAt`), when a client was last taken off the local port (`accepted`), how many couldn't be
and why (`acceptFailures`, `acceptError`, an errno), and how many files the link may hold
open (`fileLimit`). The file is written over every few seconds and removed when the link
stops, so the helper puts what it said in the log when the iPhone stops answering ("the link
said: …") and when it stops the link.

## Trying it

Neither app carries a key. Build both, set the Mac up, and pair them:

```sh
TUIST_TEAM_ID=<your team> TUIST_BUNDLE_PREFIX=<your.prefix> TUIST_DISPLAY_NAME="Nothering P2P" tuist generate
# build and run the NotheringiOS scheme on an iPhone, or, without a developer account that stays
# signed in to Xcode, build an unsigned .ipa for a tool that signs and installs it (Sideloadly, AltStore):
TUIST_BUNDLE_PREFIX=<your.prefix> Prototype/build-ios.sh   # writes Prototype/build/Nothering-P2P.ipa

Prototype/build-app.sh                                     # writes Prototype/build/Nothering Link.app
```

Open Nothering Link on the Mac, choose Set Up, then Pair iPhone… (each asks for an administrator
password). It shows a code. On the iPhone, open the app, choose Pair with a Mac, and scan it.
See "The whole Mac side as one app" below for what Set Up installs.

The link tool alone gives a SOCKS5 port, and takes the same key file the helper keeps (a
pairing's code on a line of its own):

```sh
swiftc -O -swift-version 5 -o nothering-p2p-link Prototype/MacLink/*.swift \
  iOS/App/PeerPairing.swift iOS/App/PeerTransport.swift iOS/App/PeerMux.swift iOS/App/PeerMuxConnection.swift \
  ProxyCore/Sources/ByteStream.swift ProxyCore/Sources/SocketStream.swift
./nothering-p2p-link --secret-file <key file> --port 11081
curl --socks5-hostname 127.0.0.1:11081 https://ipinfo.io/org
```

`--wireless-only` keeps the link off the cable's own network interface, to test the radio while
the iPhone is plugged in. `--no-multiplexing` goes back to a connection for every session; for an
installed link, the file `nothering-link.no-mux` in the settings folder (`/Library/Application
Support/Nothering Link`) does the same (`touch` it, and the
link restarts without multiplexing; remove it, and it is back).

## Pairing

The radio is open to anyone nearby, so the TLS between the Mac and the iPhone is keyed by
something only the two of them hold. That used to be one secret, compiled into the iPhone app and
carried inside the Mac app, which tied every build to one pair of devices. Now the two are paired:

- **On the Mac**, Pair iPhone… in Nothering Link makes 32 random bytes, hands them to the helper
  (`Helper/pair.sh`, as root, after the same password prompt Set Up uses), and shows them as a QR
  code. The key goes to the helper through a file only the user can read, whose path is the
  script's argument: it is never an argument itself, is not logged, and is in no app bundle. The
  helper keeps it in `/usr/local/libexec/nothering-tun/p2p-secret`, readable by root only.
- **On the iPhone**, Pair with a Mac scans that code (VisionKit's scanner, QR codes only) and
  keeps the key in the Keychain, for this device only: it isn't synced and doesn't move to
  another iPhone with a backup. The peer link listens only once there is a pairing. Forget This
  Mac deletes the key and closes that Mac's connections.
- **The code** is text: `nothering-pair:1:<ID>:<key>:<name>`, the key and the Mac's name in
  URL-safe base64. The ID is the first four bytes of a hash of the key, in hex. A code that is
  damaged, or of another version, is refused, and the iPhone says which.
- **The ID names the key.** It is the TLS pre-shared-key identity, and the iPhone listens with
  every pairing it holds, so one iPhone can take several Macs. The app's interface keeps one for
  now: pairing takes the place of the pairing before. The iPhone also advertises the IDs of its
  pairings beside its Bonjour service (they are no secret: TLS sends a key's ID in the clear), so
  a Mac knows which iPhone in sight is its own, leaves other people's alone, and says so when the
  one in range isn't paired with it.

The pairing is removed with the helper (Remove Helper…). If the iPhone app is signed again under
another Apple ID, its Keychain items don't follow, and it has to be paired again.

### Coming from a build with the compiled-in secret

A Mac that was set up before pairing has that secret as its key file, and an iPhone on that build
expects it. Nothing has to be done in one sitting, and the link keeps working at every step but
the one that replaces the iPhone's app:

1. **Update the Mac** (open the new Nothering Link, Update Helper…). The update keeps the key
   file, and the new link still speaks to the old iPhone app: with the old secret, and a
   connection for every session. The panel says "Still on the key from before pairing".
2. **Pair iPhone…** on the Mac, and leave the code on the screen. The new key goes above the old
   secret in the key file, and the old secret stays: an iPhone that advertises no pairing is one
   on the old build, and the link goes on using the old secret with it. The link reads the key
   file again when `pair.sh` tells it to, without restarting, so nothing that is open is cut.
   This step can be done early. (It is refused until step 1 is done: a link from before pairing
   would take the whole key file for one secret.)
3. **Update the iPhone's app.** This is the one gap: the new app has no key until it has scanned
   the code, and the Mac has no internet through the iPhone meanwhile. Nothing in step 4 needs
   the internet.
4. **Pair with a Mac** on the iPhone: scan the code. The iPhone starts listening and advertises
   the pairing, the link moves to it by itself (and to multiplexing), and the helper drops the
   old secret from the key file once the iPhone has answered to the pairing.

If the code's window was closed before the iPhone scanned it, Pair iPhone… again makes a new one;
the old secret is still there until a pairing has worked. `Tests/run.sh` plays this through: a
stand-in iPhone on the old secret, a link with a pairing above that secret, then the stand-in
replaced by a paired one, with the link left running.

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
  that one carries 8, another is opened. One without a stream for 10 seconds is closed. The
  link's own event stream, kept for half a minute after the last client as before, is what
  keeps one open while the link is in use, so an unused link keeps the radio no busier than
  it did. One that fails resets its streams, and the next session opens a new one. When a
  session's greeting goes unanswered for 10 seconds and nothing else has arrived on its
  connection, the iPhone has gone silent: that connection, and every other that was as quiet
  and goes the same way (the radio, or the cable), is dropped rather than waited on.
- **Presence.** The iPhone's app takes a Mac for gone when no new connection came for 15 seconds.
  With connections that stay open, each new stream counts as one did: over the radio as the
  wireless Mac, over the cable as a USB client. The helper's check every 9 seconds is a session
  like any other, so it still keeps the proxy on.

`PeerMux` knows no network: bytes go in through `receive` and come out of a closure, so
`Tests/MuxChecks.swift` wires two of them back to back in memory.

### A better path, and waking

Two things that two days of use showed (the interface on for about two and a half hours, and
turned off six times for an iPhone that "stopped answering", none of them a failure in the
middle of use with nothing else going on).

- **A better path.** When an iPhone is plugged in, the system tells every connection on the
  radio that there is a better path, within a minute, and it says the same to a connection that
  is on the cable already when the Mac's own networks change. The link used to take its word:
  the connection took no more streams and closed when the ones it had were over, and the next
  session made a new connection, wherever that led. On Dec 14 it let three go at once, the
  sessions after that went unanswered for 10 seconds, and all four connections were dropped as
  silent, the three that had been working among them.

  Now nothing that works is given up for a path that hasn't been shown to. Told of a better
  path for a connection on the radio, the link brings up one more connection, by the cable
  only, beside the ones it has. Only once the iPhone has answered on it (the TLS handshake and
  the greeting) do the connections on the radio stop taking streams, and each closes when the
  streams it has have ended, so nothing that is open is cut. The link's own event stream, which
  never ends, is opened again on the cable. If the iPhone doesn't answer by the cable within 10
  seconds, nothing changes, the log says so once, and the cable is tried again every half
  minute for as long as the system says there is a better path. If the cable's connection
  fails or goes silent later (the cable is pulled), the radio's connections that are still
  open take streams again. A connection on the cable isn't moved anywhere, and with "Connect
  iPhone via" set to Wireless the cable isn't tried.

  Taking the let-go out altogether would have been less code, but a link in use never runs out
  of streams (its event stream alone keeps a connection open), so it would have stayed on the
  radio for as long as it was used after the iPhone was plugged in.
- **Waking.** The iPhone gives up on a connection it hears nothing on in about 20 seconds (its
  keepalive), and nothing tells the Mac, which wakes to connections that lead nowhere. Each was
  found out by a session that went unanswered on it for 10 seconds,
  and the helper took the silence for the iPhone being gone: the interface went off two
  seconds after the lid was opened and came back ten seconds later, and three more times in
  wakes with the screen dark that lasted 2 to 11 seconds.

  Now the link notices that the Mac has slept (the clock that runs through sleep has moved
  further than the one that stops for it), and after 20 seconds or more of it drops every
  session and connection at once. If it was in use when the Mac went to sleep, it connects
  again without waiting to be asked, by opening its event stream, and keeps trying for half a
  minute. The helper, for 15 seconds after the Mac wakes (`kern.waketime`, which counts wakes
  with the screen dark), doesn't count an unanswered ask against the iPhone, and forgets what
  went unanswered before the sleep. An iPhone that is really gone turns the interface off
  about 20 to 30 seconds after the wake.

### In sight

What the system lists is not proof that the iPhone is there. On Dec 19 the Mac woke after
eight minutes of sleep, and the system listed the iPhone's listener as it had been before, on
a port that was gone (the listener had restarted meanwhile, most likely with the app). The
link said "iPhone in sight" and dialled it six times in 65 seconds, each ending in "No network
route" in the system log, until the system let the record go and a new one connected at once.
Nothing the Mac does reaches a port that is gone; what it can do is not say more than it
knows, say what would help, and be quick once the iPhone is back.

- **In sight means it answered.** The iPhone counts as in sight once it has answered a
  connection, and stops counting when the Mac has slept for 20 seconds or more, or when two
  connections in a row come to nothing while nothing else is heard from it. Until it answers
  again it is only listed (`listed` in the state file, with `unanswered`).
- **The link asks.** An iPhone that is listed and in doubt is asked by the link itself: a
  connection nobody is waiting for, greeted and left to be used or to close. At once after a
  wake and when a listing turns up afresh, then after 30 seconds, a minute, and every two
  minutes. In the Mac's short wakes with the screen dark it waits (`kern.useractive_abs_time`
  against `kern.wake_abs_time`), unless one lasts 20 seconds. So on Wi-Fi, with nothing using
  the link, "Ready · iPhone in range" is back within a second or so of a wake if the iPhone is
  there.
- **Looking afresh.** After two connections in a row that came to nothing the link stops going
  by what it was told: it drops the browser and the iPhone it remembers, and starts looking
  from scratch, then again after 6 more, 12 more, and every 24 from there. Rarely on purpose:
  what the system itself remembers is beyond the link's reach, and whether starting over makes
  it forget sooner or later isn't known (see "What is not verified"). If it hands the same
  listing over again, that is tried again, and still isn't in sight until it answers.
- **The menu bar says what to do.** With no network and an iPhone that is listed and doesn't
  answer, Nothering Link says "Open Nothering P2P on your iPhone" (after the first connection
  that came to nothing, about 10 seconds), where it used to say "Connecting to iPhone…" and
  then "iPhone not found". On Wi-Fi it says "Standing by · iPhone not answering". `tun status`
  says "listed, and not answering".
- **Turning on.** Before the interface comes up, `tun` fetches a small page through the link
  to see that the iPhone reaches the internet. A request the iPhone can't serve yet doesn't
  come good by being waited on, while a new one goes through at once: on Dec 19 two tries were
  waited out for 10 seconds each, and turning on took 30 seconds instead of 3. When the link
  has just heard from the iPhone a try now gets 4 seconds, with the next a second later, five
  in all (24 seconds at most, where it was 36). The page is Apple's 68-byte test page, not its
  250 KB front page, so that 4 seconds are enough on a slow connection.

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
the radio took 1.4 to 3.1 seconds, about what they took before, and none stayed open.
Multiplexing itself has not run on a real iPhone yet (see "What is not verified").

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
Mac under a service type of its own, so it never meets a real iPhone or an installed link), pairs
them as the apps are paired (a key made as the Mac app makes it, read back from its code as the
iPhone app reads it), and sends TCP, UDP and bursts of up to 1000 connections through them, 8 MB
each way past a reader that stalls, ends streams from either side, cuts the connections between
them mid-burst, stops the stand-in answering, plays a wake from sleep (a signal to the link,
since nothing here can put the Mac to sleep), restarts its listener, and switches its proxy off.
It does that three times: with both ends multiplexing; with the stand-in as an iPhone from before
multiplexing and pairing, and a link that holds a pairing above the old secret; and with the link
told not to multiplex. Then the stand-in changes from the old build to the paired one, and back,
under a link that keeps running. Last, a listing with no iPhone behind it (a service registered
on a port nobody listens on, as the system listed the iPhone's old listener on Dec 19): the
link must not call it in sight, must ask it by itself, look afresh after two connections that
came to nothing, and the Mac app must say "Open Nothering P2P on your iPhone" for the state it
writes; then the stand-in turns up afresh and is in sight within seconds with no client
asking, and stays out of sight after a played wake until it has answered again.

Before that it runs, without any network: the multiplexer's own checks (`Tests/MuxChecks.swift`);
the pairing's (`Tests/PairingChecks.swift`: the code made, read back, and refused when damaged or
of another version; keys and IDs; which key a Mac tries with which iPhone; TLS handshakes between
the two ends of a pairing, and against the wrong key); the UDP translation's; the link's
connections' (`Tests/LinksChecks.swift`: the iPhone's end played on two loopback ports, one
counted as the radio and one as the cable, to see what the link does when it is told of a
better path and the cable answers, never answers, answers and goes silent, or is pulled, and
what it drops after a sleep, what it does when asked with nobody waiting, and what counts as a
connection that came to nothing); `Tests/SightChecks.swift` (when the iPhone counts as in sight,
when it is asked and looked for afresh, with the clock played); `Tests/ListenerChecks.swift`
(the local port with every file descriptor used up: the client is dropped and reported, and
the next ones are taken); `Tests/helper_test.sh`, which plays a script of networks coming
and going, and of the Mac sleeping and waking, at `helper.sh` and checks what it decides, and
what it writes in the log of the link's numbers; `Tests/tun_test.sh`, which plays the tries
of the check `tun` makes before the interface comes up; and
`Tests/pairing_test.sh`, which runs `pair.sh`, `install.sh` (the daemon's settings among what
it writes) and the helper's tidying on key files in a temporary folder. It also has the Mac app draw what Pair
iPhone… shows, and reads the code back off the picture with the system's barcode reader.

## The whole Mac side as one app

The link tool only gives a SOCKS5 port. To send the whole Mac through the iPhone, and to switch by
itself, the rest of `Prototype/` wraps it:

- `Helper/`: `helper.sh` runs as root from a LaunchDaemon. It keeps the link tool running, and when
  the Mac has no Wi-Fi or Ethernet address and the iPhone answers, it brings up a sing-box TUN
  (`config.json`: a TUN inbound with a SOCKS outbound to the tool's port; private and multicast
  addresses are refused rather than sent to the iPhone) and publishes a network service so macOS
  sees a network (see #67 for why that is needed). While the interface is on, it goes by when the
  link last heard from the iPhone, and turns the interface off only once nothing has come from it
  for 12 seconds and it doesn't answer when asked, which doesn't count in the first 15 seconds
  after the Mac wakes (see "A better path, and waking"). `tun` does the switching;
  `install.sh` and `uninstall.sh` put the helper in `/usr/local/libexec/nothering-tun` and take it out.
- `Helper/pair.sh` puts a new pairing's key in the helper's key file (see "Pairing").
- `MacApp/Monitor.swift`: "Nothering Link", a menu bar app that shows which link carries the Mac's
  traffic, holds the settings, sets the helper up, and pairs the Mac with an iPhone. Two of the
  settings: "Use iPhone even on Wi-Fi" (for a network that is slow or has no internet; the Mac is
  back on it the moment the iPhone stops answering), and "Web over TCP only", off by default,
  which refuses QUIC so browsers fall back to TCP connections (`Helper/no-quic.json`, added to
  sing-box's configuration).
- `build-app.sh` builds `Nothering Link.app` with all of the above inside it, sing-box included,
  so the one app is everything a Mac needs:

```sh
Prototype/build-app.sh                   # needs Xcode; writes Prototype/build/Nothering Link.app
```

Open the app and choose Set Up, then Pair iPhone… (each asks for an administrator password). The
app is signed ad hoc, so on a Mac it was sent to, macOS blocks the first open until it is allowed
under Privacy & Security. It holds no key, so it can be passed on: each Mac it is set up on makes
its own.

## What is known

Tested on an iPhone 17 Pro and macOS 27.2.1.

- Works with the iPhone unplugged and locked, for TCP and UDP.
- The Mac's Wi-Fi has to be on. It doesn't have to be off its own network: with the Mac joined to
  Wi-Fi and the iPhone's Wi-Fi not joined, the radio carried 36 to 55 Mbps and bursts of 150
  connections, while the Mac's own Wi-Fi went from 68 to 61 Mbps and its ping to the router from
  15 to 17 ms during a download. That is what "Use iPhone even on Wi-Fi" relies on.
- With the iPhone plugged in, the link takes the cable unless "Connect iPhone via" says Wireless.
  Not at once every time: on Dec 16, with the cable in, 7 of 9 new connections came up on
  `awdl0` (whichever of the iPhone's addresses answers first carries the connection). Such a
  connection is told of a better path, and the link then moves to the cable (see "A better
  path, and waking").
- Tailscale works over the link from 2.0.2 on. Its macOS app ignores every `utun` interface when
  it decides whether the Mac has a network (`isInterestingInterface` in Tailscale's
  `net/netmon/netmon_darwin.go`), so with only the TUN it logged `link state: ... v4=false
  v6=false`, kept its control connection paused and stayed at "Starting" (Dec 17). While the TUN
  is on, `tun` now also adds `feth2710`, a fake Ethernet interface holding 192.0.2.1 (a
  documentation address that is never routed); nothing is sent through it, and Tailscale's own
  traffic still goes into the TUN. Leave Tailscale's exit node off over the link: Tailscale finds
  no default gateway here to bind its traffic to, so with an exit node its own packets would be
  routed into its own tunnel.
- 2.0.4, from two drops on Dec 19. The first is "In sight" above. In the second, sing-box
  couldn't connect to the link's local port for a minute ("dial tcp 127.0.0.1:11081: i/o
  timeout"), and the lead was the 256 open files a daemon starts out with. What was found:
  the link has raised its own limit when it starts since 2.0 (started as the helper starts it,
  it gets 10240, which it now says in the log), and on macOS a client that can't be given a
  file descriptor is dropped at once, not left to time out. So that drop was more likely the
  link not getting to run at all for a while (the Mac's swap was full) than its running out
  of descriptors. What 2.0.4 does about it is make the next one readable: the LaunchDaemon
  gives the helper, the link and sing-box 10240 files from the start; a client the link
  can't take is logged with its errno; and the state file and the log keep the numbers (see
  the state file above).
- 2.0.3, from a look through the logs (Dec 18): the link's state file is written only when it
  changes, plus every 10 seconds (rewriting it every second came to about 2 GB of disk writes a
  day); "iPhone in sight" and "out of sight" are said only once they have held for 30 seconds
  (Bonjour flapped every few seconds at times); sing-box keeps its made-up addresses across
  restarts (`experimental.cache_file`, `/var/db/nothering-tun.cache.db`), so apps holding one
  from before no longer fail with "missing fakeip record"; reverse lookups of private addresses
  and Bonjour's `_dns-sd` lookups are answered "no such name" on the Mac instead of going to
  1.1.1.1 over cellular; sing-box's lines that only say a connection ended are left out of the
  log, and every line there is stamped in ISO 8601 UTC; the log is readable by root and
  administrators only; the settings moved from `/Users/Shared`, where any account could change
  them, to `/Library/Application Support/Nothering Link`, which only the user who ran Set Up
  can write to (Update Helper… moves them); and the menu bar app looks every 4 seconds unless
  the iPhone carries the Mac, redrawing only what changed.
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
- The Mac side as it is now works with the iPhone app from before multiplexing and pairing, which
  is what a Mac that is updated first meets. On the real iPhone, over the radio and over the
  cable, with the old secret alone in the key file and with a pairing above it: TCP, UDP, and
  bursts of 100 and 150 (1.4 to 3.1 seconds for 150 over the radio, on a cellular connection that
  varied), with nothing left open afterwards. It falls back to the old secret and to a connection
  for every session, as its log says.

## What is not verified

- Pairing on a real iPhone: the camera scan, the Keychain (kept, read back after a restart and
  while locked, gone after Forget This Mac), and the listener starting once there is a key. What
  was checked instead: the code the Mac app draws reads back as its pairing with the system's
  barcode reader, and a stand-in that reads that code gets a link.
- Pair iPhone… on a Mac, past the password prompt: nothing here could type an administrator
  password. `pair.sh` and `install.sh` were run on copies, in a temporary folder, without root.
- The iPhone's advertisement of its pairings, over the radio. On this Mac the link reads it
  from the stand-in at once. If it were late or missing, a Mac with only a pairing would still
  try it; a Mac that still holds the old secret would try that first, twice, 10 seconds each,
  and then its pairing.
- Multiplexing on a real iPhone. Both ends of it have only met on this Mac, where the stand-in
  runs the iPhone's own `PeerLink`, `PeerMux` and `ProxyServer`, over loopback. Over the radio:
  how bursts, long downloads and UDP behave with streams sharing a connection that loses packets,
  and whether four connections is the right number.
- Moving to the cable when the iPhone is plugged in while the link is on the radio. That
  Network.framework reports a better path then is seen in the system log of the installed
  link: on Dec 16 each of its connections on `awdl0` was told within 5 to 65 seconds of coming
  up, and so was one on the cable's interface two seconds after the Mac's networks changed. And
  a connection with the parameters the link uses for "by the cable only" reached the iPhone's
  listener in 20 ms, as far as plain TCP goes (the key is root's). The move itself has only
  run against the stand-in (`Tests/LinksChecks.swift`), where a port stands for the cable.
- What 2.0.4 does about a listing from before a sleep, on a real iPhone. The stand-in for it
  is a service registered on a port nobody listens on, where a connection is refused at once;
  the real one went nowhere without a word ("No network route"). Not known: whether looking
  afresh makes the system let go of what it remembers any sooner (it may as well hand the same
  record over again, which is why it is done rarely), and whether `kern.useractive_abs_time`
  tells a wake with the screen dark from a real one on every Mac (if it doesn't, the iPhone
  is asked 20 seconds late, or in dark wakes too). To be seen in the log after such a wake:
  no "iPhone in sight" until "the iPhone answers to key …", and "… connections to the iPhone
  in a row came to nothing: looking for it afresh" about 25 seconds in.
- The new check before the interface comes up, against an iPhone whose cellular isn't ready:
  the tries were played by a script, not by a phone.
- The open-file limit in the LaunchDaemon: the file is checked as written, not as launchd
  applies it. After Update Helper… the link's first line in the log says what it got ("open
  files allowed: 10240").
- A real wake. The link's part is played by a signal and the helper's by a script; this Mac
  was not put to sleep, which would have cut the session doing the work. To be seen in
  `/var/log/nothering-tun.log` after the lid has been closed for a minute with the interface
  on: "the Mac was asleep for … seconds: dropping … and connecting again", perhaps "the Mac
  woke: the iPhone gets 15 seconds to answer again", and no "iPhone stopped answering".
- A Mac counted as present by its streams over the radio. The stand-in is reached over loopback,
  which it takes for the cable, so what is checked is the cable's case: a greeting alone, on a
  connection that was already open, counts as a new USB client. On a real iPhone, with "Keep
  running without a Mac" off, the proxy has to stay on through the helper's check every 9 seconds.

## What is not done

- More than one Mac in the iPhone app's interface. The Keychain store, the listener and the
  advertisement take several pairings; "Pair with a Mac" replaces the one there is.
- More than one iPhone for a Mac. The key file holds one pairing.
- Handling a denied local network permission.
- Any test of what iOS does to the listener after long lock times, suspension, or termination.

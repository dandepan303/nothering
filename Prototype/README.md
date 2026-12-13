# Wireless link prototype (issue #66)

A working prototype of a third way for the Mac to reach the iPhone's proxy: peer-to-peer Wi-Fi
(AWDL), with no cable and no Personal Hotspot. It is here to be read and tried, not merged as it is.

## What changed

**iPhone app** (`iOS/App`)

- `PeerTransport.swift`: the Bonjour service type, the connection parameters (TCP + TLS with a
  pre-shared key, `includePeerToPeer`), and a byte pipe between two `NWConnection`s.
- `PeerLink.swift`: an `NWListener` advertising the service, piping each peer connection to the
  proxy's own port on loopback. `ProxyServer` is unchanged.
- `ProxyController.swift`: starts and stops `PeerLink` with the proxy; counts peer connections apart
  from usbmux ones, which both arrive on `lo0`, and counts a Mac on the wireless link as present;
  starts the proxy with the app unless it was stopped by hand. Whether the proxy stays on after the
  last Mac leaves is the opt-in "Keep running without a Mac" setting, merged in from the
  `keep-proxy-running` branch (off by default, as upstream behaves today).
- `ContentView.swift`: a "Mac connected wirelessly" label.
- `Project.swift`: `NSBonjourServices`, and team, bundle prefix and display name from the
  environment, so a fork builds under its own IDs.

**Mac** (`Prototype/MacLink`)

A standalone command-line tool, because rebuilding the system extension needs a paid developer
account. It browses for the service, connects with the same parameters, and serves the iPhone's
proxy on a local SOCKS5 port. TCP `CONNECT` is passed straight on; `UDP ASSOCIATE` is translated
to the proxy's framed-UDP command (`0x83`). In Nothering proper this would be a transport in
`PhoneLink` next to USB and hotspot.

## Trying it

The pre-shared key is compiled into the iPhone app from `iOS/App/PeerSecret.swift`, which is not
committed. Generate one, and give the Mac tool the same value:

```sh
openssl rand -hex 32 > secret
printf 'enum PeerSecret {\n  static let value = "%s"\n}\n' "$(cat secret)" > iOS/App/PeerSecret.swift

TUIST_TEAM_ID=<your team> TUIST_BUNDLE_PREFIX=<your.prefix> TUIST_DISPLAY_NAME="Nothering P2P" tuist generate
# build and run the NotheringiOS scheme on an iPhone, then on the Mac:

swiftc -O -swift-version 5 -o nothering-p2p-link Prototype/MacLink/main.swift Prototype/MacLink/Session.swift iOS/App/PeerTransport.swift
./nothering-p2p-link --secret-file secret --port 11081
curl --socks5-hostname 127.0.0.1:11081 https://ipinfo.io/org
```

`--wireless-only` keeps the link off the cable's own network interface, to test the radio while
the iPhone is plugged in.

## The whole Mac side as one app

The link tool only gives a SOCKS5 port. To send the whole Mac through the iPhone, and to switch by
itself, the rest of `Prototype/` wraps it:

- `Helper/`: `helper.sh` runs as root from a LaunchDaemon. It keeps the link tool running, and when
  the Mac has no Wi-Fi or Ethernet address and the iPhone answers, it brings up a sing-box TUN
  (`config.json`: a TUN inbound with a SOCKS outbound to the tool's port) and publishes a network
  service so macOS sees a network (see #67 for why that is needed). `tun` does the switching;
  `install.sh` and `uninstall.sh` put the helper in `/usr/local/libexec/nothering-tun` and take it out.
- `MacApp/Monitor.swift`: "Nothering Link", a menu bar app that shows which link carries the Mac's
  traffic, holds the settings, and sets the helper up.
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
- The Mac's Wi-Fi has to be on but not joined to a network.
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

## What is not done

- Pairing. The key is compiled in for one Mac.
- Handling a denied local network permission.
- Any test of what iOS does to the listener after long lock times, suspension, or termination.

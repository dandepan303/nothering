import Foundation
import Network

// nothering-p2p-link: the Mac's end of the link to the iPhone's proxy.
//
// It finds the iPhone by Bonjour, over peer-to-peer Wi-Fi (no cable, no shared network) or over
// the cable's own network interface when the iPhone is plugged in, and serves it on a local
// port. Anything that speaks SOCKS5 to 127.0.0.1:<port> then goes out through the iPhone: TCP
// (CONNECT) passed straight on, UDP (UDP ASSOCIATE) translated to the framing its proxy takes.
// Each of those is a stream inside one of a few connections kept to the iPhone, or, with an
// iPhone from before multiplexing, a connection of its own (see PhoneLinks).
//
//   nothering-p2p-link --secret-file PATH [--port 11081] [--state-file PATH] [--wireless-only]
//                      [--no-multiplexing]
//
//   --state-file       write what the link is doing, as JSON, about once a second (for the menu
//                      bar monitor, and for the helper, which goes by when the iPhone was last
//                      heard from)
//   --wireless-only    keep off the cable's interface, to test the radio while plugged in
//   --no-multiplexing  a connection for every session, as before multiplexing. The file
//                      /Users/Shared/nothering-link.no-mux does the same for an installed link.

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(64)
}

func log(_ message: String) {
  let stamp = ISO8601DateFormatter().string(from: Date())
  FileHandle.standardError.write(Data("[\(stamp)] \(message)\n".utf8))
}

var port: UInt16 = 11081
var secretFile: String?
var stateFile: String?
var wirelessOnly = false
var noMultiplexing = false
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
  let argument = arguments.removeFirst()
  switch argument {
  case "--port":
    guard let value = arguments.first.flatMap({ UInt16($0) }) else { fail("--port needs a number") }
    port = value
    arguments.removeFirst()
  case "--secret-file":
    guard let value = arguments.first else { fail("--secret-file needs a path") }
    secretFile = (value as NSString).expandingTildeInPath
    arguments.removeFirst()
  case "--state-file":
    guard let value = arguments.first else { fail("--state-file needs a path") }
    stateFile = (value as NSString).expandingTildeInPath
    arguments.removeFirst()
  case "--wireless-only":
    wirelessOnly = true
  case "--no-multiplexing":
    noMultiplexing = true
  default:
    fail("usage: nothering-p2p-link --secret-file PATH [--port 11081] [--state-file PATH] [--wireless-only] [--no-multiplexing]")
  }
}
guard let secretFile, let raw = try? String(contentsOfFile: secretFile, encoding: .utf8) else {
  fail("can't read the secret file")
}
let secret = raw.trimmingCharacters(in: .whitespacesAndNewlines)
guard !secret.isEmpty else { fail("the secret file is empty") }
PeerTransport.raiseFileLimit()
// The tests look for a service of their own, so they never meet a real iPhone (nor the real link them).
let serviceType = ProcessInfo.processInfo.environment["NOTHERING_P2P_SERVICE"] ?? PeerTransport.serviceType

// Which way to reach the iPhone, as the menu bar app's setting says: a one-word file, absent for auto.
let viaFile = "/Users/Shared/nothering-link.via"
func readVia() -> String {
  let word = (try? String(contentsOfFile: viaFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  return ["cable", "wireless"].contains(word) ? word : "auto"
}
let via = wirelessOnly ? "wireless" : readVia()
if via != "auto" { log("reaching the iPhone by \(via) only") }

// A way back to a connection for every session, should sharing them ever be what is wrong: the
// file is there or it isn't.
let noMuxFile = "/Users/Shared/nothering-link.no-mux"
func readMultiplexes() -> Bool {
  !noMultiplexing && !FileManager.default.fileExists(atPath: noMuxFile)
}
let multiplexes = readMultiplexes()
if !multiplexes { log("not multiplexing: a connection for every session") }

let queue = DispatchQueue(label: "nothering.p2p.link")
PeerTransport.onFailure = { log($0) }

var phones: [NWEndpoint] = []
// Bonjour drops the iPhone for a moment whenever the Mac's DNS settings change, which is exactly
// when the link gets used. So the last iPhone seen stays usable for a short while after it vanishes.
var lastPhone: NWEndpoint?
var lastSeen = Date.distantPast
let grace: TimeInterval = 20

var pipes: [ObjectIdentifier: ClientSession] = [:]
/// What carried the most recent session, and when: the link has no carrier until it's used.
var carrier: PeerTransport.Carrier?
var carrierSeen = Date.distantPast
/// When the iPhone was last heard from: it answered a greeting, or sent something.
var lastAnswered = Date.distantPast
/// When a client last connected: the event stream is only kept while the link is in use.
var lastClient = Date.distantPast
var bytesUp: UInt64 = 0
var bytesDown: UInt64 = 0
var connections: UInt64 = 0

// Look for the iPhone's service, on peer-to-peer Wi-Fi as well as any network or cable both are on.
let browseParameters = NWParameters()
browseParameters.includePeerToPeer = via != "cable" // cable only: leave the peer-to-peer radio alone
let browser = NWBrowser(for: .bonjour(type: serviceType, domain: nil), using: browseParameters)
browser.browseResultsChangedHandler = { results, _ in
  let found = results.map(\.endpoint)
  if found.isEmpty != phones.isEmpty {
    log(found.isEmpty ? "iPhone out of sight" : "iPhone in sight")
  }
  phones = found
  if let phone = found.first {
    lastPhone = phone
    lastSeen = Date()
  } else if lastPhone != nil {
    lastSeen = Date() // the grace period starts when it vanishes
  }
}
browser.stateUpdateHandler = { state in
  if case .failed(let error) = state {
    log("browsing failed: \(error)")
    exit(1) // launchd starts it again
  }
}
browser.start(queue: queue)

// Serve it on loopback only.
let localParameters = NWParameters.tcp
localParameters.allowLocalEndpointReuse = true
localParameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
let listener: NWListener
do {
  listener = try NWListener(using: localParameters)
} catch {
  fail("can't listen on 127.0.0.1:\(port): \(error)")
}
/// A connection to the iPhone as it was last seen, which stays usable for a short while after it
/// goes out of sight. Nil once it has been out of sight for longer.
func connectToPhone() -> NWConnection? {
  guard let phone = phones.first ?? (Date().timeIntervalSince(lastSeen) < grace ? lastPhone : nil) else { return nil }
  return NWConnection(to: phone, using: PeerTransport.parameters(secret: secret, wirelessOnly: via == "wireless", cableOnly: via == "cable"))
}

// The iPhone's proxy says on its event stream when it is stopped or its app is closed.
var phoneStopped = false
let links = PhoneLinks(queue: queue, offersMultiplexing: multiplexes, connect: connectToPhone)
links.log = { log($0) }
// Whatever arrives on a connection that is shared says the iPhone is there, whoever it is for.
links.onHeard = {
  if !phoneStopped { lastAnswered = Date() }
}
let watch = PhoneWatch(queue: queue, connect: connectToPhone, onEvent: { event in
  log(event == .stopped ? "the proxy was stopped on the iPhone" : "Nothering was closed on the iPhone")
  // What it sent before no longer says it is there.
  phoneStopped = true
  lastAnswered = .distantPast
})

listener.newConnectionHandler = { client in
  guard phones.first != nil || Date().timeIntervalSince(lastSeen) < grace else {
    client.cancel()
    return
  }
  lastClient = Date()
  var id: ObjectIdentifier?
  let pipe = ClientSession(client: client, links: links, queue: queue) {
    if let id { pipes[id] = nil }
  }
  id = ObjectIdentifier(pipe)
  pipes[ObjectIdentifier(pipe)] = pipe
  pipe.onReady = { peer in
    connections += 1
    carrierSeen = Date()
    lastAnswered = Date()
    phoneStopped = false
    let now = PeerTransport.carrier(of: peer)
    if now != carrier, let now {
      log("link carried by \(now.rawValue)")
    }
    carrier = now ?? carrier
  }
  pipe.onBytes = { towardsPhone, count in
    if towardsPhone {
      bytesUp += UInt64(count)
    } else {
      bytesDown += UInt64(count)
      if !phoneStopped { lastAnswered = Date() }
    }
  }
  pipe.start()
}
listener.stateUpdateHandler = { state in
  switch state {
  case .ready:
    log("serving the iPhone's proxy on 127.0.0.1:\(port)")
  case .failed(let error):
    log("local listener failed: \(error)")
    exit(1)
  default:
    break
  }
}
listener.start(queue: queue)

// The setting changed: start over with it. The helper starts the link again within seconds.
let viaTimer = DispatchSource.makeTimerSource(queue: queue)
viaTimer.schedule(deadline: .now() + 2, repeating: 2)
viaTimer.setEventHandler {
  if !wirelessOnly, readVia() != via {
    log("the connect-via setting changed: restarting")
    exit(0)
  }
  if readMultiplexes() != multiplexes {
    log("the multiplexing setting changed: restarting")
    exit(0)
  }
}
viaTimer.resume()

// Keep the event stream while clients are coming, and for half a minute after the last one.
let watchTimer = DispatchSource.makeTimerSource(queue: queue)
watchTimer.schedule(deadline: .now() + 1, repeating: 1)
watchTimer.setEventHandler {
  watch.want(Date().timeIntervalSince(lastClient) < 30)
}
watchTimer.resume()

// Say what the link is doing, for the menu bar monitor, the helper and `tun status`.
var stateTimer: DispatchSourceTimer? // kept here: a timer nothing holds on to stops
if let stateFile {
  let timer = DispatchSource.makeTimerSource(queue: queue)
  stateTimer = timer
  timer.schedule(deadline: .now(), repeating: 1)
  timer.setEventHandler {
    let inSight = !phones.isEmpty
    // A carrier is only as fresh as the last connection it carried.
    let current = Date().timeIntervalSince(carrierSeen) < 30 ? carrier?.rawValue ?? "" : ""
    let state: [String: Any] = [
      "updated": Date().timeIntervalSince1970,
      "inSight": inSight,
      "carrier": current,
      // When the iPhone was last heard from (0: not yet, or it said it stopped). The helper goes
      // by this before it opens a connection of its own to ask.
      "answered": max(lastAnswered.timeIntervalSince1970, 0),
      "watching": watch.isOpen,
      "active": pipes.count,
      "pending": pipes.values.filter(\.isPending).count,
      "connections": connections,
      // Whether sessions share connections to the iPhone, how many of those are open, and how
      // many streams they carry. With an iPhone from before multiplexing: false, 0 and 0.
      "multiplexed": links.isMultiplexing,
      "links": links.connectionCount,
      "streams": links.streamCount,
      "up": bytesUp,
      "down": bytesDown,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
    let url = URL(fileURLWithPath: stateFile)
    try? data.write(to: url, options: .atomic)
    // Readable by the person at the screen even when root wrote it.
    chmod(stateFile, 0o644)
  }
  timer.resume()
}

dispatchMain()

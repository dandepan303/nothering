import Foundation
import Network
import ProxyCore

// A stand-in for the iPhone app, for the tests: the same proxy and the same peer link, on this
// Mac. It advertises a service type of its own, so the real link never takes it for an iPhone.
//
//   fake-phone --pairing-file PATH --service _nothering-tst._tcp [--port 21080]
//              [--old-secret-file PATH] [--no-multiplexing] [--status-file PATH]
//
//   --pairing-file     the code of a pairing, as the app reads it off the Mac's screen
//   --old-secret-file  stand in for an iPhone from before pairing instead, whose app had one
//                      secret compiled in
//   --no-multiplexing  answer as an iPhone from before multiplexing does: a session per connection
//   --status-file      write what the app goes by, as JSON, a few times a second: the proxy's
//                      counts, and how long ago a Mac last came in over the radio
//
//   SIGUSR1  stop the proxy as the app does when it's switched off, then exit
//   SIGUSR2  restart the peer link, as when iOS takes the listener down: it comes back on a new port
//   SIGHUP   cut every multiplexed connection, as the radio dropping out does

func fail(_ message: String) -> Never {
  FileHandle.standardError.write(Data((message + "\n").utf8))
  exit(64)
}

var port: UInt16 = 21080
var pairingFile: String?
var oldSecretFile: String?
var service: String?
var statusFile: String?
var multiplexes = true
var arguments = Array(CommandLine.arguments.dropFirst())
while !arguments.isEmpty {
  let name = arguments.removeFirst()
  if name == "--no-multiplexing" {
    multiplexes = false
    continue
  }
  guard !arguments.isEmpty else { fail("\(name) needs a value") }
  let value = arguments.removeFirst()
  switch name {
  case "--port": port = UInt16(value) ?? port
  case "--pairing-file": pairingFile = value
  case "--old-secret-file": oldSecretFile = value
  case "--service": service = value
  case "--status-file": statusFile = value
  default: fail("unknown argument \(name)")
  }
}
guard let service, pairingFile != nil || oldSecretFile != nil else {
  fail("usage: fake-phone --pairing-file PATH --service TYPE [--port 21080] [--old-secret-file PATH] [--no-multiplexing] [--status-file PATH]")
}
guard service != PeerTransport.serviceType else { fail("not the real service type: the real link would connect here") }
var keys: [PeerTransport.Key] = []
if let pairingFile {
  // As the app does with what its camera read: the code becomes a pairing, and the pairing a key.
  guard let code = try? String(contentsOfFile: pairingFile, encoding: .utf8) else { fail("can't read the pairing file") }
  do {
    keys.append(PeerTransport.Key(try PeerPairing(code: code)))
  } catch {
    fail("the pairing file doesn't hold a pairing code: \(error)")
  }
}
if let oldSecretFile {
  guard let raw = try? String(contentsOfFile: oldSecretFile, encoding: .utf8) else { fail("can't read the old secret file") }
  keys.append(PeerTransport.Key(oldSecret: raw.trimmingCharacters(in: .whitespacesAndNewlines)))
}

PeerTransport.raiseFileLimit()
// The proxy leaves by whatever network this Mac has, and takes its own clients from loopback only.
let server = ProxyServer(configuration: .init(
  port: NWEndpoint.Port(rawValue: port)!,
  requiredInterfaceType: nil,
  isInterfaceAllowed: { $0 == "lo0" }
))
let link = PeerLink(serviceType: service, multiplexes: multiplexes)

signal(SIGUSR1, SIG_IGN)
signal(SIGUSR2, SIG_IGN)
signal(SIGHUP, SIG_IGN)
let stop = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
stop.setEventHandler {
  link.stop()
  server.send(.stopped)
  server.stop()
  // The app goes on running after it stops the proxy; leaving at once would cut off what it just sent.
  DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { exit(0) }
}
stop.resume()
let restart = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
restart.setEventHandler {
  link.stop()
  link.start(serving: server, keys: keys)
}
restart.resume()
let drop = DispatchSource.makeSignalSource(signal: SIGHUP, queue: .main)
drop.setEventHandler { link.dropConnections() }
drop.resume()

// What `ProxyController` reads every second to decide whether a Mac is there.
var statusTimer: DispatchSourceTimer?
if let statusFile {
  let timer = DispatchSource.makeTimerSource(queue: .main)
  statusTimer = timer
  timer.schedule(deadline: .now(), repeating: 0.25)
  timer.setEventHandler {
    let stats = server.currentStats()
    let wireless = link.lastWirelessConnection().map { (ContinuousClock.now - $0) / .seconds(1) }
    let status: [String: Any] = [
      "active": stats.activeConnections,
      "total": stats.totalConnections,
      "usb": stats.totalUSBConnections,
      "wirelessAgo": wireless ?? -1,
    ]
    guard let data = try? JSONSerialization.data(withJSONObject: status, options: [.sortedKeys]) else { return }
    try? data.write(to: URL(fileURLWithPath: statusFile), options: .atomic)
  }
  timer.resume()
}

Task {
  do {
    try await server.start()
  } catch {
    fail("the proxy didn't start: \(error.localizedDescription)")
  }
  link.start(serving: server, keys: keys)
  print("ready")
  fflush(stdout)
}
dispatchMain()

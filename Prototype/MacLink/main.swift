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
//   --secret-file      the key file: the code of the pairing with the iPhone on a line of its
//                      own (what Pair iPhone… in Nothering Link shows as a QR code), and below
//                      it, on a Mac set up before pairing, the secret from then, which is used
//                      for as long as the iPhone doesn't take the pairing
//   --state-file       write what the link is doing, as JSON, within a second of a change and
//                      every 10 seconds regardless (for the menu bar monitor, and for the
//                      helper, which goes by when the iPhone was last heard from)
//   --wireless-only    keep off the cable's interface, to test the radio while plugged in
//   --no-multiplexing  a connection for every session, as before multiplexing. The file
//                      nothering-link.no-mux in the settings folder (/Library/Application
//                      Support/Nothering Link) does the same for an installed link.

func fail(_ message: String) -> Never {
  log(message)
  exit(64)
}

/// A line for the helper's log, stamped as the helper and tun stamp theirs: ISO 8601, UTC.
func log(_ message: String) {
  let stamp = ISO8601DateFormatter().string(from: Date())
  FileHandle.standardError.write(Data("[\(stamp)] link: \(message)\n".utf8))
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
guard let secretFile else { fail("--secret-file is needed: the key file") }
/// The keys in the key file, in its order. Nil when it can't be read or holds none.
func readKeys() -> [PeerTransport.Key]? {
  guard let raw = try? String(contentsOfFile: secretFile, encoding: .utf8) else { return nil }
  let (keys, unreadable) = PeerTransport.keys(inFile: raw)
  if unreadable > 0 { log("\(unreadable) line(s) of the key file look like a pairing and aren't one: left out") }
  return keys.isEmpty ? nil : keys
}
guard var keys = readKeys() else { fail("the key file can't be read, or holds no key: pair an iPhone from Nothering Link") }
// Every local client is a socket, and a process starts out allowed 256 open files. The limit is
// raised as far as it goes, and said, so that the log shows what the link really runs with.
PeerTransport.raiseFileLimit()
var fileLimit = rlimit()
getrlimit(RLIMIT_NOFILE, &fileLimit)
log("open files allowed: \(fileLimit.rlim_cur)")
// The tests look for a service of their own, so they never meet a real iPhone (nor the real link them).
let serviceType = ProcessInfo.processInfo.environment["NOTHERING_P2P_SERVICE"] ?? PeerTransport.serviceType

// The menu bar app's settings, in a folder only the person who set the helper up (and root) can
// write to.
let settingsFolder = "/Library/Application Support/Nothering Link"
// Which way to reach the iPhone, as the menu bar app's setting says: a one-word file, absent for auto.
let viaFile = settingsFolder + "/nothering-link.via"
func readVia() -> String {
  let word = (try? String(contentsOfFile: viaFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
  return ["cable", "wireless"].contains(word) ? word : "auto"
}
let via = wirelessOnly ? "wireless" : readVia()
if via != "auto" { log("reaching the iPhone by \(via) only") }
// Keys are named by their pairing's ID, which is no secret: it is sent in the clear.
log("keys: \(keys.map(\.label).joined(separator: ", then "))")

// A way back to a connection for every session, should sharing them ever be what is wrong: the
// file is there or it isn't.
let noMuxFile = settingsFolder + "/nothering-link.no-mux"
func readMultiplexes() -> Bool {
  !noMultiplexing && !FileManager.default.fileExists(atPath: noMuxFile)
}
let multiplexes = readMultiplexes()
if !multiplexes { log("not multiplexing: a connection for every session") }

let queue = DispatchQueue(label: "nothering.p2p.link")
PeerTransport.onFailure = { log($0) }

/// An iPhone in sight that this Mac has a key for, and which of its keys to try, likeliest first.
struct Phone: Equatable {
  let endpoint: NWEndpoint
  let keys: [Int]
}

var phones: [Phone] = []
/// The key the iPhone in sight last answered to, by its place in `keys`. Forgotten whenever
/// what is in sight, or what it advertises, changes: that may be another build of its app.
var settledKey: Int?
/// iPhones in sight that are paired, and not with this Mac.
var strangers = 0
// Bonjour drops the iPhone for a moment whenever the Mac's DNS settings change, which is exactly
// when the link gets used. So the last iPhone seen stays usable for a short while after it vanishes.
var lastPhone: Phone?
var lastSeen = Date.distantPast
let grace: TimeInterval = 20
/// Whether the iPhone counts as in sight: it is listed, and the last word from it was an
/// answer (see `Sight`). What is listed may be what the system remembered from before a sleep.
var sighting = Sight()
/// Whether the iPhone is in sight, as the log and the state file say it. Bonjour drops it and
/// finds it again every few seconds at times (with the Mac waking briefly in the background), so
/// a change that comes of the list is only said once it has held for half a minute; the link
/// itself goes by what is listed right now. The first sighting is said at once, and so is what
/// the link knows for certain: that the iPhone answered, or didn't.
var saysInSight = false
var everInSight = false
var sightChanged = Date.distantPast
let sightHold = ProcessInfo.processInfo.environment["NOTHERING_P2P_SIGHT_HOLD"].flatMap { TimeInterval($0) } ?? 30
func settleSight(certain: Bool = false) {
  let inSight = sighting.isInSight
  guard inSight != saysInSight else { return }
  guard certain || !everInSight || Date().timeIntervalSince(sightChanged) >= sightHold else { return }
  saysInSight = inSight
  everInSight = everInSight || inSight
  if inSight {
    log("iPhone in sight (key \(keys[phones[0].keys[0]].label))")
  } else if sighting.isListed {
    log("iPhone listed, and not answering: not in sight until it answers (its app may have stopped: open Nothering P2P on it)")
  } else {
    log("iPhone out of sight")
  }
}

/// Whether someone is at the Mac: its last wake was one with the screen on. While it sleeps
/// the Mac wakes by itself for a few seconds at a time, and nobody reads its menu bar then.
/// (The tests say which it is, whatever the Mac they run on is doing.)
let attendedOverride = ProcessInfo.processInfo.environment["NOTHERING_P2P_ATTENDED"].map { $0 == "1" }
func isAttended() -> Bool {
  if let attendedOverride { return attendedOverride }
  func ticks(_ name: String) -> UInt64? {
    var value: UInt64 = 0
    var size = MemoryLayout<UInt64>.size
    return sysctlbyname(name, &value, &size, nil, 0) == 0 ? value : nil
  }
  guard let woke = ticks("kern.wake_abs_time"), let active = ticks("kern.useractive_abs_time") else { return true }
  return active >= woke
}

// How long a connection gets to come up: 10 seconds, which the tests don't wait out every time.
let answerTime = ProcessInfo.processInfo.environment["NOTHERING_P2P_ANSWER"].flatMap { TimeInterval($0) } ?? 10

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
/// The most sessions that were open at once since the link started, and when. The state file is
/// written over every few seconds: this is what tells afterwards how full the link got.
var peakActive = 0
var peakAt = Date.distantPast

/// What the local port's own queue knows: when a client was last taken off it, and how often
/// one couldn't be. Kept under a lock, since the link's queue reads it for the state file,
/// and so that it goes on being true while the link's queue is busy or stuck.
final class AcceptTally {
  private let lock = NSLock()
  private var last = Date.distantPast
  private var failures = 0
  private var code: Int32 = 0
  private var unsaid = 0
  private var said = Date.distantPast

  func accepted() {
    lock.withLock { last = Date() }
  }

  /// Counts a client that couldn't be taken. Returns how many there were since it was last
  /// said, once every 10 seconds at most: while it lasts, it happens to every client.
  func failed(_ errno: Int32) -> Int? {
    lock.withLock {
      failures += 1
      code = errno
      unsaid += 1
      guard Date().timeIntervalSince(said) >= 10 else { return nil }
      said = Date()
      defer { unsaid = 0 }
      return unsaid
    }
  }

  var snapshot: (last: Date, failures: Int, code: Int32) {
    lock.withLock { (last, failures, code) }
  }
}
let acceptTally = AcceptTally()

// Look for the iPhone's service, on peer-to-peer Wi-Fi as well as any network or cable both are on.
let browseParameters = NWParameters()
browseParameters.includePeerToPeer = via != "cable" // cable only: leave the peer-to-peer radio alone
/// Takes stock of the iPhones in sight: which are this Mac's, and which key each takes.
func sight(_ results: Set<NWBrowser.Result>) {
  var found: [Phone] = []
  var unpaired = 0
  for result in results {
    let candidates = PeerTransport.candidates(among: keys, for: PeerTransport.advertisedIDs(in: result.metadata))
    if candidates.isEmpty { unpaired += 1 } else { found.append(Phone(endpoint: result.endpoint, keys: candidates)) }
  }
  if found.isEmpty != phones.isEmpty { sightChanged = Date() }
  if unpaired != strangers, unpaired > 0 {
    log("an iPhone in sight isn't paired with this Mac: pair it from Nothering Link, or it is someone else's")
  }
  if found != phones { settledKey = nil }
  phones = found
  strangers = unpaired
  sighting.listed(!found.isEmpty)
  if let phone = found.first {
    lastPhone = phone
    lastSeen = Date()
  } else if lastPhone != nil {
    lastSeen = Date() // the grace period starts when it vanishes
  }
}
/// Starts looking. With each iPhone comes what it advertises: the IDs of the pairings it holds.
func browse() -> NWBrowser {
  let browser = NWBrowser(for: .bonjourWithTXTRecord(type: serviceType, domain: nil), using: browseParameters)
  browser.browseResultsChangedHandler = { results, _ in sight(results) }
  browser.stateUpdateHandler = { state in
    if case .failed(let error) = state {
      log("browsing failed: \(error)")
      exit(1) // launchd starts it again
    }
  }
  browser.start(queue: queue)
  return browser
}
var browser = browse()

/// Connections to what is listed keep coming to nothing: the link stops going by it. It lets go
/// of what it was told, the iPhone it remembers included, and starts looking from scratch, so
/// that the next connection is made to what is found from here on. What the system itself
/// remembers is beyond the link's reach: if it hands the same listing over again, that is
/// tried again, and is still not counted as in sight until it answers.
func lookAfresh() {
  browser.browseResultsChangedHandler = nil
  browser.stateUpdateHandler = nil
  browser.cancel()
  if !phones.isEmpty { sightChanged = Date() }
  phones = []
  lastPhone = nil
  settledKey = nil
  sighting.lookingBegan()
  browser = browse()
}

/// A connection to the iPhone came to nothing. While the iPhone is being heard from on other
/// connections it is plainly there, and the one that failed says nothing about that: in a
/// burst, the connections that don't get through all give up at the same moment.
func missedPhone() {
  guard Date().timeIntervalSince(lastAnswered) >= answerTime else { return }
  let wasDoubted = sighting.isDoubted
  let afresh = sighting.missed()
  if !wasDoubted, sighting.isDoubted { settleSight(certain: true) }
  guard afresh else { return }
  log("\(sighting.unanswered) connections to the iPhone in a row came to nothing: looking for it afresh (if its app has stopped, open Nothering P2P on the iPhone)")
  lookAfresh()
}

/// The iPhone answered, or sent something: it is there.
let heardPhone = {
  guard sighting.isDoubted || sighting.unanswered > 0 else { return }
  sighting.answered()
  settleSight(certain: true)
}

/// A connection to the iPhone as it was last seen, which stays usable for a short while after it
/// goes out of sight. Nil once it has been out of sight for longer.
///
/// It is made with the key the iPhone last answered to, as long as it has stayed in sight
/// advertising the same, and otherwise with the likeliest of those its advertisement allows. `missed` connections in a row
/// that didn't come up move it on to the iPhone's next key, if it has another, two tries each:
/// an iPhone that is merely out of reach for a moment shouldn't cost a try with the wrong key.
///
/// `byCable` asks for one that goes by the cable only, which the link tries when the system
/// says a connection on the radio has a better path. Nil when the setting says wireless only.
func connectToPhone(missed: Int, byCable: Bool) -> (connection: NWConnection, key: String)? {
  if byCable, via == "wireless" { return nil }
  guard let phone = phones.first ?? (Date().timeIntervalSince(lastSeen) < grace ? lastPhone : nil) else { return nil }
  var order = phone.keys
  if let settled = settledKey.flatMap(order.firstIndex) {
    order.insert(order.remove(at: settled), at: 0)
  }
  let key = keys[order[(missed / 2) % order.count]]
  let parameters = PeerTransport.parameters(keys: [key], wirelessOnly: via == "wireless", cableOnly: via == "cable" || byCable)
  return (NWConnection(to: phone.endpoint, using: parameters), key.label)
}

var phoneStopped = false
// How long the link holds on to the iPhone after its last client: the event stream for half a
// minute, and a connection without a stream for 10 seconds. The tests don't wait that long.
let lingerOverride = ProcessInfo.processInfo.environment["NOTHERING_P2P_IDLE"].flatMap { TimeInterval($0) }
let watchLinger = lingerOverride ?? 30
let links = PhoneLinks(queue: queue, offersMultiplexing: multiplexes, idleTimeout: lingerOverride ?? 10, answerTimeout: answerTime, connect: connectToPhone)
links.log = { log($0) }
links.onAnswered = { label in
  settledKey = keys.firstIndex { $0.label == label }
  heardPhone()
}
// Whatever arrives on a connection that is shared says the iPhone is there, whoever it is for.
links.onHeard = {
  if !phoneStopped { lastAnswered = Date() }
  heardPhone()
}
links.onMissed = { missedPhone() }

// The iPhone's proxy says on its event stream when it is stopped or its app is closed.
let watch = PhoneWatch(queue: queue, open: links.open, onEvent: { event in
  log(event == .stopped ? "the proxy was stopped on the iPhone" : "Nothering was closed on the iPhone")
  // What it sent before no longer says it is there.
  phoneStopped = true
  lastAnswered = .distantPast
})
// The event stream never ends by itself, so it would keep a connection on the radio open for as
// long as the link is in use: once the link has moved to the cable, it is opened again there.
links.onMoved = { watch.reopen() }

// Serve it on loopback only.
func accept(_ fd: Int32) {
  guard !phones.isEmpty || Date().timeIntervalSince(lastSeen) < grace else {
    close(fd)
    return
  }
  let client = SocketStream(fd: fd, queue: queue)
  lastClient = Date()
  var id: ObjectIdentifier?
  let pipe = ClientSession(client: client, links: links, queue: queue) {
    if let id { pipes[id] = nil }
  }
  id = ObjectIdentifier(pipe)
  pipes[ObjectIdentifier(pipe)] = pipe
  if pipes.count > peakActive {
    peakActive = pipes.count
    peakAt = Date()
  }
  pipe.onReady = { peer in
    connections += 1
    carrierSeen = Date()
    lastAnswered = Date()
    phoneStopped = false
    heardPhone()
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
      heardPhone()
    }
  }
  pipe.start()
}
let listener: LocalListener
do {
  listener = try LocalListener(port: port, onAccept: { fd in
    acceptTally.accepted()
    queue.async { accept(fd) }
  }, onFailure: { code in
    // Said from the port's own queue: the link's may be what is stuck.
    guard let count = acceptTally.failed(code) else { return }
    log("\(count) local client(s) couldn't be taken, and were dropped: \(String(cString: strerror(code))) (errno \(code)). Open files allowed: \(fileLimit.rlim_cur)")
  })
  log("serving the iPhone's proxy on 127.0.0.1:\(port)")
} catch {
  fail("can't listen on 127.0.0.1:\(port): \(error)")
}

// A hangup signal says the key file changed (pair.sh sends it): the keys are read again, and the
// iPhones in sight looked at again with them. Nothing that is open is touched, so pairing a Mac
// doesn't cut what it is doing. A connection made with a key that has gone from the file lives
// until it closes.
signal(SIGHUP, SIG_IGN)
let keysChanged = DispatchSource.makeSignalSource(signal: SIGHUP, queue: queue)
keysChanged.setEventHandler {
  guard let read = readKeys() else { return log("the key file changed and can't be read, or holds no key: keeping the keys as they were") }
  keys = read
  settledKey = nil
  log("the key file changed. keys: \(keys.map(\.label).joined(separator: ", then "))")
  // What was remembered of the iPhone names keys by their place in the old list.
  lastPhone = nil
  phones = []
  sight(browser.browseResults)
}
keysChanged.resume()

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

// A Mac that was asleep comes back to connections that lead nowhere: the iPhone gives up on a
// connection it hears nothing on in about 20 seconds (its keepalive: three probes 5 seconds
// apart, after 5 idle), and nothing tells the Mac. Left alone, each connection was found out
// by a session that went unanswered on it for 10 seconds, and the helper, which asks through
// the link, took the silence for the iPhone being gone. So after a sleep that long everything
// is dropped at once, and if the link was in use when the Mac went to sleep, it connects again
// without waiting to be asked: the event stream is opened, as it is for a client.

/// How long the Mac has been asleep since it started up, in seconds: the clock that runs
/// through sleep, less the one that stops for it.
func timeAsleep() -> TimeInterval {
  let throughSleep = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
  let awake = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
  return throughSleep > awake ? TimeInterval(throughSleep - awake) / 1e9 : 0
}

/// A sleep this long has cost every connection to the iPhone. After a shorter one they may
/// have come through, and are left to show it.
let sleepThatDrops: TimeInterval = 20

func woke(after asleep: TimeInterval) {
  // What is listed is what the system knew before the sleep. It counts as in sight again once
  // the iPhone has answered: the connection made below asks it, or else the link's own (see
  // the timer that keeps the event stream).
  sighting.woke()
  if saysInSight {
    saysInSight = false
    log("the Mac woke: the iPhone counts as in sight again once it answers")
  }
  let wasInUse = Date().timeIntervalSince(lastClient) - asleep < watchLinger
  guard wasInUse || !pipes.isEmpty || links.connectionCount > 0 else { return }
  log("the Mac was asleep for \(Int(asleep)) seconds: dropping \(pipes.count) session(s) and \(links.connectionCount) connection(s)\(wasInUse ? ", and connecting again" : "")")
  for pipe in Array(pipes.values) {
    pipe.close()
  }
  links.dropAll()
  guard wasInUse else { return }
  lastClient = Date()
  // If the event stream was wanted, what it holds is gone; if not, it is wanted now.
  watch.reopen()
  watch.want(true)
}

var asleepBefore = timeAsleep()
let wakeTimer = DispatchSource.makeTimerSource(queue: queue)
wakeTimer.schedule(deadline: .now() + 1, repeating: 1)
wakeTimer.setEventHandler {
  let asleep = timeAsleep()
  if asleep - asleepBefore >= sleepThatDrops { woke(after: asleep - asleepBefore) }
  asleepBefore = asleep
}
wakeTimer.resume()

// The tests can't put the Mac to sleep: this signal plays a wake.
signal(SIGUSR1, SIG_IGN)
let wakePlayed = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: queue)
wakePlayed.setEventHandler { woke(after: 0) }
wakePlayed.resume()

// Keep the event stream while clients are coming, and for half a minute after the last one.
let watchTimer = DispatchSource.makeTimerSource(queue: queue)
watchTimer.schedule(deadline: .now() + 1, repeating: 1)
watchTimer.setEventHandler {
  watch.want(Date().timeIntervalSince(lastClient) < watchLinger)
  // An iPhone that is listed and hasn't answered (since the Mac woke, or at all) is asked.
  if sighting.askIsDue(attended: isAttended()) {
    sighting.didAsk()
    links.probe()
  }
  settleSight()
}
watchTimer.resume()

// Say what the link is doing, for the menu bar monitor, the helper and `tun status`. Looked at
// every second, written only when something in it changed, and every 10 seconds regardless, so
// readers can tell the link is alive: rewritten every second it came to about 2 GB of disk
// writes a day.
var stateTimer: DispatchSourceTimer? // kept here: a timer nothing holds on to stops
var stateWritten: (body: Data, at: Date)?
let stateHeartbeat: TimeInterval = 10
if let stateFile {
  let timer = DispatchSource.makeTimerSource(queue: queue)
  stateTimer = timer
  timer.schedule(deadline: .now(), repeating: 1)
  timer.setEventHandler {
    let inSight = saysInSight
    let taken = acceptTally.snapshot
    // A carrier is only as fresh as the last connection it carried.
    let current = Date().timeIntervalSince(carrierSeen) < 30 ? carrier?.rawValue ?? "" : ""
    var state: [String: Any] = [
      "inSight": inSight,
      // Whether the system lists an iPhone of this Mac's at all, answering or not, and how many
      // connections to it in a row have come to nothing. Listed, not in sight and unanswered:
      // its app has most likely stopped, and the menu bar says to open it.
      "listed": sighting.isListed,
      "unanswered": sighting.unanswered,
      "carrier": current,
      // When the iPhone was last heard from (0: not yet, or it said it stopped). The helper goes
      // by this before it opens a connection of its own to ask.
      "answered": max(lastAnswered.timeIntervalSince1970, 0),
      "watching": watch.isOpen,
      "active": pipes.count,
      "pending": pipes.values.filter(\.isPending).count,
      // How full the link got: the most sessions open at once since it started, and when (0:
      // none yet). And its local port: when a client was last taken off it (0: none yet), how
      // many couldn't be, the last reason (an errno; 24 is "too many open files"), and how
      // many files the link may hold open. The helper puts these in the log when the iPhone
      // stops answering and when it stops the link, since this file doesn't outlast either.
      "peak": peakActive,
      "peakAt": max(peakAt.timeIntervalSince1970.rounded(), 0),
      "accepted": max(taken.last.timeIntervalSince1970.rounded(), 0),
      "acceptFailures": taken.failures,
      "acceptError": taken.code,
      "fileLimit": fileLimit.rlim_cur,
      "connections": connections,
      // Whether sessions share connections to the iPhone, how many of those are open, and how
      // many streams they carry. With an iPhone from before multiplexing: false, 0 and 0.
      "multiplexed": links.isMultiplexing,
      // Which key the iPhone last answered to: a pairing's ID, "old" for the secret from before
      // pairing, or nothing while it hasn't answered.
      "key": links.answeredKey ?? "",
      // How many iPhones are in sight that are paired, and not with this Mac.
      "strangers": strangers,
      "links": links.connectionCount,
      "streams": links.streamCount,
      "up": bytesUp,
      "down": bytesDown,
    ]
    guard let body = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
    if let written = stateWritten, written.body == body, Date().timeIntervalSince(written.at) < stateHeartbeat { return }
    stateWritten = (body, Date())
    state["updated"] = Date().timeIntervalSince1970
    guard let data = try? JSONSerialization.data(withJSONObject: state, options: [.sortedKeys]) else { return }
    let url = URL(fileURLWithPath: stateFile)
    try? data.write(to: url, options: .atomic)
    // Readable by the person at the screen even when root wrote it.
    chmod(stateFile, 0o644)
  }
  timer.resume()
}

dispatchMain()

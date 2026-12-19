import Foundation
import Network

// Checks for PhoneLinks, run by Tests/run.sh: what the link does when the system says there is
// a better path to the iPhone, when the Mac has been asleep, and when it asks the iPhone on its
// own account or a connection comes to nothing.
//
// The iPhone's end is played here, on loopback, over plain TCP: nothing is advertised and
// nothing is looked up. It listens on two ports. A connection to the first counts as one over
// the radio, a connection to the second as one by the cable, which is all that tells them apart
// to PhoneLinks. The system's word that there is a better path is given by calling what its
// handler calls.

let lock = NSLock()
var failures = 0
var checks = 0
func check(_ condition: Bool, _ what: String) {
  lock.withLock {
    checks += 1
    if !condition {
      failures += 1
      print("FAILED: \(what)")
    }
  }
}

/// One way to the stand-in iPhone: a port, and how the iPhone behaves on it.
final class Path {
  enum Manner {
    /// As the iPhone's app does: it takes up multiplexing, and echoes every stream.
    case answers
    /// It takes up multiplexing, and then says nothing on any stream.
    case mute
    /// The connection comes up, and the greeting is never answered.
    case silent
    /// The connection comes up and is closed.
    case closes
  }

  let queue: DispatchQueue
  let listener: NWListener
  var manner = Manner.answers
  /// How many connections came in.
  var arrived = 0
  /// The multiplexed connections that are open.
  var open: [PeerMuxConnection] = []
  private var held: [NWConnection] = []
  private var streams: [PeerMuxStream] = []

  init(queue: DispatchQueue) {
    self.queue = queue
    let parameters = NWParameters.tcp
    parameters.requiredInterfaceType = .loopback
    listener = try! NWListener(using: parameters, on: .any)
    let ready = DispatchSemaphore(value: 0)
    listener.stateUpdateHandler = { state in
      if case .ready = state { ready.signal() }
    }
    listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
    listener.start(queue: queue)
    ready.wait()
  }

  var port: NWEndpoint.Port { listener.port! }

  private func accept(_ connection: NWConnection) {
    arrived += 1
    held.append(connection)
    connection.start(queue: queue)
    if manner == .closes { return connection.cancel() }
    connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, _, _ in
      guard let self, data.map({ [UInt8]($0) }) == [0x05, 0x02, 0x00, PeerTransport.multiplexMethod], manner != .silent else { return }
      let muxed = PeerMuxConnection(connection, opens: false)
      open.append(muxed)
      muxed.onClose = { [weak self, weak muxed] in self?.open.removeAll { $0 === muxed } }
      muxed.mux.onStream = { [weak self] stream in
        guard let self else { return }
        streams.append(stream)
        if manner == .answers { echo(stream) }
      }
      connection.send(content: Data([0x05, PeerTransport.multiplexMethod]), completion: .contentProcessed { _ in })
      muxed.start()
    }
  }

  private func echo(_ stream: PeerMuxStream) {
    stream.read(minimum: 1, maximum: 65536) { [weak self] data, isComplete, error in
      if let data, !data.isEmpty { stream.write(data) { _ in } }
      if isComplete || error != nil { return stream.cancel() }
      self?.echo(stream)
    }
  }

  /// Every connection goes at once, as when the cable is pulled.
  func cut() {
    for connection in open {
      connection.close()
    }
  }
}

/// A link, the two ways to the stand-in iPhone, and what the link said.
final class World {
  let queue = DispatchQueue(label: "links-checks")
  let radio: Path
  let cable: Path
  private(set) var links: PhoneLinks!
  var said: [String] = []
  /// How many times the link asked for a connection by the cable.
  var cableAsked = 0
  var moved = 0
  /// How many connections the iPhone answered, and how many came to nothing.
  var answered = 0
  var missed = 0
  /// An ordinary connection goes to a port nobody listens on, as to an iPhone that isn't there.
  var radioIsDead = false
  private static let onQueue = DispatchSpecificKey<Bool>()

  /// `ordinary` is what an ordinary connection counts as. `cableAllowed` is off when the
  /// setting says wireless only.
  init(settleTime: TimeInterval = 30, answerTimeout: TimeInterval = 10, ordinary: PeerTransport.Carrier = .wireless, cableAllowed: Bool = true) {
    queue.setSpecific(key: Self.onQueue, value: true)
    radio = Path(queue: queue)
    cable = Path(queue: queue)
    let radioPort = radio.port
    let cablePort = cable.port
    links = PhoneLinks(
      queue: queue,
      settleTime: settleTime,
      answerTimeout: answerTimeout,
      carrier: { connection in
        if case .hostPort(_, let port) = connection.endpoint, port == cablePort { return .cable }
        return ordinary
      },
      connect: { [unowned self] _, byCable in
        if byCable {
          cableAsked += 1
          guard cableAllowed else { return nil }
        }
        return (NWConnection(host: "127.0.0.1", port: byCable ? cablePort : radioIsDead ? 9 : radioPort, using: .tcp), "test")
      }
    )
    links.log = { [unowned self] in said.append($0) }
    links.onMoved = { [unowned self] in moved += 1 }
    links.onAnswered = { [unowned self] _ in answered += 1 }
    links.onMissed = { [unowned self] in missed += 1 }
  }

  /// Runs `body` on the link's queue, where everything of the link's is used.
  func on<T>(_ body: () -> T) -> T {
    DispatchQueue.getSpecific(key: Self.onQueue) == true ? body() : queue.sync(execute: body)
  }

  /// Waits for something to be so, looking on the link's queue.
  func wait(_ seconds: TimeInterval = 3, until condition: @escaping () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
      if on(condition) { return true }
      usleep(20000)
    }
    return on(condition)
  }

  func says(_ words: String) -> Int {
    on { said.filter { $0.contains(words) }.count }
  }

  /// The system says the connection that carries `session` has a better path, or has none any more.
  func betterPath(than session: Session, _ better: Bool = true) {
    on { links.betterPath(than: session.way!.connection, better) }
  }

  func isByCable(_ session: Session) -> Bool {
    on {
      if case .hostPort(_, let port)? = session.way?.connection.endpoint { return port == cable.port }
      return false
    }
  }
}

/// What a client's session is to the link: it asks for a way to the iPhone, and uses it.
final class Session {
  let world: World
  private(set) var way: PhoneLinks.Way?
  /// Whether the link has answered, with a way or without one.
  private(set) var isAnswered = false
  private var request: PhoneLinks.Request?

  init(_ world: World) {
    self.world = world
    world.on {
      request = world.links.open { [self] way in
        self.way = way
        isAnswered = true
      }
    }
  }

  /// A session that has its way to the iPhone, or nil if it didn't get one in time.
  static func open(_ world: World) -> Session? {
    let session = Session(world)
    return world.wait(until: { session.way != nil }) ? session : nil
  }

  /// Sends a word, and says whether it comes back within a second.
  func echoes(_ word: String) -> Bool {
    guard let side = world.on({ way?.side }) else { return false }
    let sent = Data(word.utf8)
    var back: Data?
    world.on {
      side.write(sent) { _ in }
      side.read(minimum: sent.count, maximum: sent.count) { data, _, _ in back = data }
    }
    return world.wait(1) { back == sent }
  }

  /// Whether the stream has failed: its connection went.
  func isCut() -> Bool {
    guard let side = world.on({ way?.side }) else { return true }
    var failed = false
    world.on {
      side.read(minimum: 1, maximum: 1) { _, _, error in failed = error != nil }
    }
    return world.wait(1) { failed }
  }

  func end() {
    world.on {
      request?.cancel()
      way?.side.cancel()
    }
  }
}

// MARK: - A better path

/// The cable never works: nothing on the radio is touched, however often it is tried.
func nothingIsLetGoForACableThatFails() {
  let world = World(settleTime: 0.5)
  world.on { world.cable.manner = .closes }
  guard let first = Session.open(world) else { return check(false, "a session gets a stream") }
  check(first.echoes("one") && !world.isByCable(first), "a session goes over the radio")

  world.betterPath(than: first)
  check(world.wait { world.cable.arrived >= 1 }, "told of a better path, the link tries the cable")
  check(world.wait { world.says("doesn't answer by the cable") == 1 }, "and says so when the iPhone doesn't answer there")
  check(world.on { world.links.connectionCount } == 1 && first.echoes("two"), "the connection on the radio is kept, and its stream goes on")
  let second = Session.open(world)
  check(second.map { $0.echoes("three") && !world.isByCable($0) } ?? false, "and it takes new streams as before")

  check(world.wait { world.cable.arrived >= 3 }, "the cable is tried again after a while, for as long as the system says so")
  check(world.says("doesn't answer by the cable") == 1, "which is said once, not at every try")
  check(world.on { world.moved } == 0 && first.echoes("four"), "and still nothing on the radio is let go")

  world.betterPath(than: first, false)
  let tries = world.on { world.cable.arrived }
  usleep(1_500_000)
  check(world.on { world.cable.arrived } <= tries + 1, "once the system says there is no better path, the tries stop")
}

/// What happened on Dec 14: the cable's connection comes up, and the iPhone says nothing on it
/// for 10 seconds. The link used to let the radio's connections go the moment it was told of the
/// better path.
func nothingIsLetGoWhileTheCableIsSilent() {
  let world = World()
  world.on { world.cable.manner = .silent }
  guard let first = Session.open(world) else { return check(false, "a session gets a stream") }
  world.betterPath(than: first)
  check(world.wait { world.cable.arrived == 1 }, "the cable's connection comes up")
  for round in 1...4 {
    usleep(2_000_000)
    let session = Session.open(world)
    check(session.map { $0.echoes("during \(round)") && !world.isByCable($0) } ?? false, "while the iPhone is silent on the cable, new streams go over the radio (\(round * 2) s)")
    session?.end()
  }
  check(world.wait(4) { world.says("doesn't answer by the cable") == 1 }, "after 10 seconds the try is given up")
  check(world.on { world.links.connectionCount } == 1 && first.echoes("after"), "and the radio carries on, with what was open on it")
  check(world.on { world.cableAsked } == 1, "the cable isn't tried again for half a minute")
}

/// The cable answers: the link moves to it, and cuts nothing.
func theLinkMovesOnceTheCableAnswers() {
  let world = World()
  guard let first = Session.open(world) else { return check(false, "a session gets a stream") }
  check(world.on { world.moved } == 0, "nothing moves before the system says there is a better path")

  world.betterPath(than: first)
  check(world.wait { world.says("answers by the cable: 1 connection(s) on the radio are let go as their streams end") == 1 },
        "the iPhone answers by the cable, and the link says the radio is let go")
  check(world.on { world.moved } == 1, "whoever holds a stream that never ends is told, once")
  check(world.on { world.links.connectionCount } == 2 && first.echoes("still here"), "a stream that is open on the radio goes on")
  let second = Session.open(world)
  check(second.map { $0.echoes("new") && world.isByCable($0) } ?? false, "new streams go by the cable")
  check(world.on { world.radio.open.count } == 1, "the radio's connection stays for as long as it has a stream")
  first.end()
  check(world.wait { world.links.connectionCount == 1 && world.radio.open.isEmpty }, "and closes when its last stream has ended")
  check(world.on { world.cableAsked } == 1 && world.on { world.cable.arrived } == 1, "one connection by the cable was all it took")

  // On the cable there is nothing better to move to.
  world.betterPath(than: second!)
  usleep(300_000)
  check(world.on { world.cableAsked } == 1, "a connection that is on the cable isn't moved")
}

/// The cable answers the connection, and then nothing on it: sessions go unanswered there, and
/// the link drops it as it drops any connection that went silent. The connections on the radio
/// were being let go, and have been as quiet, since nothing new was put on them. They are kept.
func aCableThatGoesSilentDoesNotTakeTheRadioWithIt() {
  let world = World()
  guard let first = Session.open(world) else { return check(false, "a session gets a stream") }
  world.on { world.cable.manner = .mute }
  world.betterPath(than: first)
  check(world.wait { world.says("answers by the cable") == 1 }, "the iPhone answers by the cable")
  guard let second = Session.open(world) else { return check(false, "a session gets a stream by the cable") }
  check(world.isByCable(second) && !second.echoes("anyone"), "and then says nothing on it")

  // What a session does when its greeting has gone unanswered for 10 seconds.
  usleep(9_200_000)
  world.on { world.links.unanswered(on: second.way!.connection) }
  check(world.says("a session unanswered: dropping 1 connection(s)") == 1, "the silent connection is dropped, and only that one (\(world.on { world.said }))")
  check(second.isCut(), "its streams fail")
  check(world.says("take streams again") == 1 && world.on { world.links.connectionCount } == 1, "the radio's connection is kept")
  check(first.echoes("still here"), "with the stream that was open on it")
  let third = Session.open(world)
  check(third.map { $0.echoes("back") && !world.isByCable($0) } ?? false, "and it takes new streams again")
}

/// The cable is pulled after the link moved to it.
func aCableThatIsPulledGivesTheRadioBack() {
  let world = World()
  guard let first = Session.open(world) else { return check(false, "a session gets a stream") }
  world.betterPath(than: first)
  check(world.wait { world.says("answers by the cable") == 1 }, "the link moves to the cable")
  guard let second = Session.open(world) else { return check(false, "a session gets a stream by the cable") }
  world.on { world.cable.cut() }
  check(second.isCut(), "pulling the cable cuts what was on it")
  check(world.wait { world.says("take streams again") == 1 }, "the link says the radio is back in use")
  let third = Session.open(world)
  check(third.map { $0.echoes("radio") && !world.isByCable($0) } ?? false, "new streams go over the radio's connection, which was still open")
  check(first.echoes("unharmed"), "and what was open on it never noticed")
  check(world.on { world.radio.arrived } == 1, "no new connection was needed")
}

/// Where there is no cable to move to, the system's word changes nothing.
func noCableNoMove() {
  // A link that is on the cable already.
  var world = World(ordinary: .cable)
  guard let first = Session.open(world) else { return check(false, "a session gets a stream") }
  world.betterPath(than: first)
  usleep(300_000)
  check(world.on { world.cableAsked } == 0 && first.echoes("cable"), "a link on the cable doesn't look for a better path")

  // The setting says wireless only.
  world = World(cableAllowed: false)
  guard let second = Session.open(world) else { return check(false, "a session gets a stream") }
  world.betterPath(than: second)
  usleep(300_000)
  check(world.on { world.cableAsked } == 1 && world.on { world.cable.arrived } == 0, "with wireless only, no connection is made by the cable")
  check(world.on { world.links.connectionCount } == 1 && second.echoes("radio"), "and the radio carries on")
  let third = Session.open(world)
  check(third?.echoes("more") ?? false, "with new streams too")
}

// MARK: - Waking

/// The Mac was asleep: everything is dropped at once, and the next session gets a new connection.
func everythingIsDroppedAfterASleep() {
  let world = World()
  guard let first = Session.open(world), let second = Session.open(world) else { return check(false, "sessions get streams") }
  check(first.echoes("one") && second.echoes("two"), "two sessions share a connection")

  world.on { world.links.dropAll() }
  check(world.on { world.links.connectionCount } == 0 && world.on { world.links.streamCount } == 0, "after a sleep the link holds nothing")
  check(first.isCut() && second.isCut(), "its sessions' streams fail at once")
  check(world.wait { world.radio.open.isEmpty }, "and the iPhone's end sees the connection close")
  let third = Session.open(world)
  check(third?.echoes("three") ?? false, "the next session gets a stream")
  check(world.on { world.radio.arrived } == 2, "on a new connection")

  // A session that was waiting for a connection which hadn't come up is told there is none.
  world.on {
    world.links.dropAll()
    world.radio.manner = .silent
  }
  let waiting = Session(world)
  check(world.wait { world.radio.arrived == 3 } && !world.on { waiting.isAnswered }, "a session waits for a connection that is coming up")
  world.on {
    world.links.dropAll()
    world.radio.manner = .answers
  }
  check(world.on { waiting.isAnswered && waiting.way == nil }, "and is told at once that it won't")
  let fourth = Session.open(world)
  check(fourth?.echoes("four") ?? false, "the session after it gets a stream, on a connection made afresh")
}

// MARK: - Asking, and missing

/// The link asks the iPhone on its own account: a connection nobody is waiting for.
func theLinkAsksOnItsOwnAccount() {
  let world = World()
  world.on { world.links.probe() }
  check(world.wait { world.answered == 1 }, "asked with nobody waiting, the iPhone answers, and the link says so")
  check(world.on { world.links.connectionCount == 1 && world.links.streamCount == 0 && world.missed == 0 },
        "the connection stays, with no stream on it, and nothing counts as missed")
  let session = Session.open(world)
  check(session?.echoes("on it") ?? false, "the next session gets a stream")
  check(world.on { world.radio.arrived } == 1, "on that connection: no second one was made")

  // While a connection is coming up, asking again adds nothing.
  let quiet = World(answerTimeout: 1)
  quiet.on {
    quiet.radio.manner = .silent
    quiet.links.probe()
    quiet.links.probe()
  }
  let waiting = Session(quiet)
  check(quiet.wait { quiet.radio.arrived == 1 } && !quiet.on { waiting.isAnswered }, "asked twice, and by a session, while one connection is coming up: one connection")
  check(quiet.wait { quiet.missed == 1 }, "its greeting goes unanswered: one miss, not three")
  check(quiet.on { waiting.isAnswered && waiting.way == nil }, "and the session is told there is no way to the iPhone")
}

/// Every way an ordinary connection can come to nothing counts as a miss, once.
func whatCountsAsAMiss() {
  // The connection never comes up: nobody listens where the iPhone was.
  var world = World(answerTimeout: 1)
  world.on {
    world.radioIsDead = true
    world.links.probe()
  }
  check(world.wait { world.missed == 1 }, "a connection that doesn't come up is a miss")
  usleep(300_000)
  check(world.on { world.missed == 1 && world.answered == 0 && world.links.connectionCount == 0 }, "one miss for one connection, and nothing is kept of it")

  // It comes up and is closed before the greeting is answered.
  world = World(answerTimeout: 1)
  world.on {
    world.radio.manner = .closes
    world.links.probe()
  }
  check(world.wait { world.missed == 1 }, "a connection the iPhone closes unanswered is a miss")
  usleep(1_300_000)
  check(world.on { world.missed } == 1, "counted once, not again when its time is up")

  // An iPhone that answers the greeting, and then goes silent with a session on it.
  world = World(answerTimeout: 1)
  world.on { world.radio.manner = .mute }
  guard let session = Session.open(world) else { return check(false, "a session gets a stream") }
  check(world.on { world.answered == 1 && world.missed == 0 }, "the iPhone answered the connection")
  world.on { world.links.unanswered(on: session.way!.connection) }
  check(world.on { world.missed } == 1, "a session left unanswered on a silent connection is a miss")

  // A try at the cable that fails gave nothing up, and isn't one.
  world = World(settleTime: 0.5)
  world.on { world.cable.manner = .closes }
  guard let first = Session.open(world) else { return check(false, "a session gets a stream") }
  world.betterPath(than: first)
  check(world.wait { world.says("doesn't answer by the cable") == 1 }, "the cable is tried, and fails")
  check(world.on { world.missed } == 0 && first.echoes("unharmed"), "which isn't a miss: the radio works")
}

@main
enum Checks {
  static func main() {
    // The two that wait out 10 seconds run beside the rest.
    let slow = [nothingIsLetGoWhileTheCableIsSilent, aCableThatGoesSilentDoesNotTakeTheRadioWithIt]
    let done = DispatchGroup()
    for body in slow {
      done.enter()
      Thread.detachNewThread {
        body()
        done.leave()
      }
    }
    Thread.detachNewThread {
      nothingIsLetGoForACableThatFails()
      theLinkMovesOnceTheCableAnswers()
      aCableThatIsPulledGivesTheRadioBack()
      noCableNoMove()
      everythingIsDroppedAfterASleep()
      theLinkAsksOnItsOwnAccount()
      whatCountsAsAMiss()
      done.wait()
      print(failures == 0 ? "links: ok (\(checks) checks)" : "links: \(failures) of \(checks) failed")
      exit(failures == 0 ? 0 : 1)
    }
    dispatchMain()
  }
}

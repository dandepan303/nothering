import Foundation
import Network

// A session talks to the iPhone through a `ByteStream` (the proxy's own, compiled into this tool
// with its socket): a stream inside a multiplexed connection, or a connection of the session's
// own when the iPhone doesn't multiplex.
extension PeerMuxStream: ByteStream {}

/// The Mac's connections to the iPhone.
///
/// Every connection opens with a greeting that offers multiplexing. An iPhone that takes it up
/// gets a few long-lived connections, and each session is a stream inside one of them: no
/// lookup, no TCP connection and no TLS handshake of its own, which is what made bursts queue.
/// An iPhone from before multiplexing answers the greeting as it always did, and each session
/// gets a connection of its own, as before. Which of the two it is shows with every answer, so
/// an iPhone that is updated, or put back, is followed without anything being restarted.
///
/// The same goes for the key. A Mac that was set up before pairing holds two: its pairing's,
/// and the secret an iPhone on the build from before pairing still expects. Which one an iPhone
/// takes is known from what it advertises (see `PeerTransport.candidates`), and a connection is
/// made with that one; when connections don't come up, the other gets its turn.
final class PhoneLinks {
  /// A session's way to the iPhone.
  struct Way {
    let side: ByteStream
    /// The connection that carries it: the stream's, or the session's own.
    let connection: NWConnection
    /// Whether it is a stream, which has yet to be greeted, or a connection of the session's
    /// own, whose greeting the iPhone has answered.
    let isStream: Bool
  }

  /// Something waiting for a way to the iPhone.
  final class Request {
    fileprivate var completion: ((Way?) -> Void)?

    fileprivate init(_ completion: @escaping (Way?) -> Void) {
      self.completion = completion
    }

    /// The way isn't wanted any more. Nothing is called after this.
    func cancel() {
      completion = nil
    }

    fileprivate var isWaiting: Bool { completion != nil }

    fileprivate func answer(_ way: Way?) {
      let completion = self.completion
      self.completion = nil
      completion?(way)
    }
  }

  private enum Mode {
    /// Not known yet: the first answer tells.
    case unknown
    case multiplexed
    /// The iPhone doesn't multiplex: a connection for every session.
    case single
  }

  private final class Link {
    let connection: PeerMuxConnection
    /// What carries it. A connection doesn't move, so this is as it was when it came up.
    let carrier: PeerTransport.Carrier?
    /// When anything last arrived on it.
    var heard = Date()
    /// Takes no new streams, and closes once the ones it has are gone.
    var isRetiring = false
    /// Whether the system says there is a better path to the iPhone than the one it is on.
    var hasBetterPath = false
    var idle: DispatchWorkItem?

    init(_ connection: PeerMuxConnection, carrier: PeerTransport.Carrier?) {
      self.connection = connection
      self.carrier = carrier
    }

    var load: Int { connection.mux.streamCount }
  }

  /// The most connections kept to the iPhone at once.
  static let limit = 4
  /// Once the least loaded connection carries this many streams, another is opened beside it:
  /// streams on one connection wait for each other's lost packets.
  static let crowd = 8
  /// A connection with no stream on it for this long is closed (10 seconds, unless a test says
  /// otherwise). The radio stays busy while a connection is open, so an unused link holds none,
  /// as before. While the link is in use, the event stream is what keeps one connection open.
  private let idleTimeout: TimeInterval
  /// How long a new connection gets to come up and have its greeting answered (10 seconds,
  /// unless a test says otherwise).
  private let answerTimeout: TimeInterval
  /// How long the cable is left alone after it was tried (30 seconds, unless a test says
  /// otherwise), so that paths which keep changing don't cost a connection each time.
  private let settleTime: TimeInterval

  private let queue: DispatchQueue
  private let connect: (Int, Bool) -> (connection: NWConnection, key: String)?
  private let carrier: (NWConnection) -> PeerTransport.Carrier?
  /// How many connections in a row didn't come up. A refused key shows as just that, so the
  /// count is what gives the iPhone's other keys their turn.
  private var missed = 0
  private var missLogged = Date.distantPast
  private let offersMultiplexing: Bool
  private var mode = Mode.unknown
  private var links: [Link] = []
  /// Connections that are coming up, or whose greeting the iPhone hasn't answered yet.
  private var attempts: [ObjectIdentifier: NWConnection] = [:]
  private var waiting: [Request] = []
  /// The one of `attempts` that is being brought up by the cable, for the connections on the
  /// radio to make way for once the iPhone has answered on it (see `betterPath`).
  private var cable: ObjectIdentifier?
  private var cableTried = Date.distantPast
  /// Whether the last try at the cable came to nothing, which is said once, not at every try.
  private var cableUnanswered = false

  /// Called when anything arrives on a multiplexed connection: the iPhone is there.
  var onHeard: (() -> Void)?
  /// Called with what is worth a line in the log.
  var log: ((String) -> Void)?
  /// Called with what the key is called, each time the iPhone answers a connection made with it.
  var onAnswered: ((String) -> Void)?
  /// Called when the connections on the radio have made way for one by the cable. Whoever holds
  /// a stream that never ends by itself can open it again, on the cable.
  var onMoved: (() -> Void)?
  /// Called when an ordinary connection came to nothing: it didn't come up, its greeting went
  /// unanswered, or the iPhone went silent on it. A try at the cable doesn't count: nothing
  /// was given up for it.
  var onMissed: (() -> Void)?

  /// The key the iPhone last answered to, by what it is called. Nil until it has answered.
  private(set) var answeredKey: String?
  /// Whether sessions are streams inside shared connections.
  var isMultiplexing: Bool { mode == .multiplexed }
  /// How many multiplexed connections are open.
  var connectionCount: Int { links.count }
  /// How many streams are open inside them.
  var streamCount: Int { links.reduce(0) { $0 + $1.load } }

  /// `connect` makes a connection to the iPhone, not yet started, and says what the key it uses
  /// is called; nil while no iPhone of this Mac's is in sight. It is told how many connections
  /// in a row didn't come up, to choose another key by, and whether the connection is to go by
  /// the cable only (nil, then, if the cable isn't to be used).
  /// Without `offersMultiplexing` the greeting is the one from before multiplexing.
  /// `carrier` says what carries a connection that is up.
  init(
    queue: DispatchQueue,
    offersMultiplexing: Bool = true,
    idleTimeout: TimeInterval = 10,
    settleTime: TimeInterval = 30,
    answerTimeout: TimeInterval = 10,
    carrier: @escaping (NWConnection) -> PeerTransport.Carrier? = PeerTransport.carrier(of:),
    connect: @escaping (_ missed: Int, _ byCable: Bool) -> (connection: NWConnection, key: String)?
  ) {
    self.queue = queue
    self.offersMultiplexing = offersMultiplexing
    self.idleTimeout = idleTimeout
    self.settleTime = settleTime
    self.answerTimeout = answerTimeout
    self.carrier = carrier
    self.connect = connect
  }

  /// Asks for a way to the iPhone. `completion` gets it, at once when a multiplexed connection is
  /// open, or nil if the iPhone can't be reached.
  @discardableResult
  func open(_ completion: @escaping (Way?) -> Void) -> Request {
    let request = Request(completion)
    if let link = leastLoaded() {
      give(request, streamOn: link)
    } else {
      waiting.append(request)
      // One connection will carry everyone who is waiting, if the iPhone multiplexes. If it
      // doesn't, each needs a connection of its own.
      if mode == .single || attempts.isEmpty { attempt() }
    }
    return request
  }

  /// Asks the iPhone whether it is there, on the link's own account: a connection is brought up
  /// and greeted as for a session, with nobody waiting for it. `onAnswered` or `onMissed` says
  /// how it went. One that an iPhone takes up multiplexing on stays, for the next streams, and
  /// is closed like any other once it has been idle; otherwise it is closed at once. Nothing is
  /// done while a connection is coming up already: that one says as much.
  func probe() {
    guard attempts.isEmpty else { return }
    attempt()
  }

  /// A session's greeting went unanswered on a stream for as long as it waits. The iPhone's
  /// proxy answers a greeting at once, so if nothing at all came over that connection meanwhile,
  /// the connection is what is wrong: an iPhone that went out of range leaves it open until TCP
  /// gives up, which takes far longer. It is dropped, and with it every other connection that
  /// has been as quiet and goes the same way to the same iPhone: otherwise the next sessions
  /// would find them out one at a time, 10 seconds each. One that goes another way (the radio,
  /// when it was the cable that went silent) is left alone: it says nothing because nothing new
  /// was put on it. The next session makes a new connection, as every session did before
  /// connections were shared.
  func unanswered(on connection: NWConnection) {
    let quiet = { [answerTimeout] (link: Link) in Date().timeIntervalSince(link.heard) >= answerTimeout - 1 }
    guard let link = links.first(where: { $0.connection.connection === connection }), quiet(link) else { return }
    let silent = links.filter { quiet($0) && $0.carrier == link.carrier }
    log?("nothing from the iPhone for \(Int(Date().timeIntervalSince(link.heard))) seconds, and a session unanswered: dropping \(silent.count) connection(s)")
    for link in silent {
      link.connection.close()
    }
    onMissed?()
  }

  /// The Mac was asleep for long enough that the iPhone has given up on every connection there
  /// was: they are all closed, so that nothing waits on one of them, and whoever was waiting
  /// for a connection is told there is none. The next `open` makes a new one.
  func dropAll() {
    let held = links
    links = []
    for link in held {
      link.idle?.cancel()
      link.connection.close()
    }
    for connection in attempts.values {
      connection.stateUpdateHandler = nil
      connection.cancel()
    }
    attempts = [:]
    cable = nil
    let requests = waiting
    waiting = []
    for request in requests {
      request.answer(nil)
    }
  }

  // MARK: Streams

  private func leastLoaded() -> Link? {
    links.filter { !$0.isRetiring }.min { $0.load < $1.load }
  }

  private func give(_ request: Request, streamOn link: Link) {
    guard request.isWaiting else { return }
    guard let stream = link.connection.mux.open() else {
      // The connection has used up its stream IDs.
      retire(link)
      waiting.append(request)
      if attempts.isEmpty { attempt() }
      return
    }
    link.idle?.cancel()
    link.idle = nil
    request.answer(Way(side: stream, connection: link.connection.connection, isStream: true))
    if let least = leastLoaded(), least.load >= Self.crowd, links.count + attempts.count < Self.limit {
      attempt()
    }
  }

  private func add(_ connection: NWConnection) {
    let muxed = PeerMuxConnection(connection, opens: true)
    let link = Link(muxed, carrier: carrier(connection))
    links.append(link)
    muxed.onReceive = { [weak self, weak link] _ in
      link?.heard = Date()
      self?.onHeard?()
    }
    muxed.onClose = { [weak self, weak link] in
      guard let self, let link else { return }
      link.idle?.cancel()
      // One that was closed from here has left the list already.
      guard let index = links.firstIndex(where: { $0 === link }) else { return }
      links.remove(at: index)
      keepWhatIsLeft()
    }
    muxed.mux.onEmpty = { [weak self, weak link] in
      guard let self, let link else { return }
      rest(link)
    }
    muxed.start()
    rest(link)
  }

  /// A connection with nothing on it: closed if it stays that way, or at once if it is retiring.
  private func rest(_ link: Link) {
    guard link.load == 0 else { return }
    if link.isRetiring { return close(link) }
    link.idle?.cancel()
    let idle = DispatchWorkItem { [weak self, weak link] in
      guard let self, let link, link.load == 0 else { return }
      close(link)
    }
    link.idle = idle
    queue.asyncAfter(deadline: .now() + idleTimeout, execute: idle)
  }

  private func retire(_ link: Link) {
    link.isRetiring = true
    if link.load == 0 { close(link) }
  }

  private func close(_ link: Link) {
    links.removeAll { $0 === link }
    link.connection.finish()
  }

  // MARK: A better path

  /// The system says whether a connection could go a better way. For one on the radio that
  /// is the cable of an iPhone that has been plugged in, and nothing else is worth moving for.
  ///
  /// A connection doesn't move, and the system's word is no promise that the iPhone answers on
  /// the cable: it says so the moment the cable's interface is there, and also when the Mac's
  /// own networks change. So nothing that works is let go for it. A connection is brought up
  /// by the cable beside the ones there are, and only once the iPhone has answered on it do the
  /// ones on the radio make way (see `answeredByCable`). Until then, and if it never answers,
  /// they carry on as they were.
  func betterPath(than connection: NWConnection, _ better: Bool = true) {
    guard let link = links.first(where: { $0.connection.connection === connection }) else { return }
    link.hasBetterPath = better
    if better { seekCable() }
  }

  /// Tries the cable, if a connection on the radio is said to have a better path, no try is
  /// under way, and the last one was a while ago.
  private func seekCable() {
    guard mode == .multiplexed, cable == nil, Date().timeIntervalSince(cableTried) >= settleTime,
          links.contains(where: { $0.hasBetterPath && !$0.isRetiring && $0.carrier == .wireless })
    else { return }
    cableTried = Date()
    attempt(byCable: true)
  }

  /// Tries the cable again once it has been left alone for long enough, if there is still a
  /// connection on the radio that is said to have a better path.
  private func seekCableLater() {
    queue.asyncAfter(deadline: .now() + settleTime + 0.1) { [weak self] in self?.seekCable() }
  }

  /// The iPhone answered on the connection that was brought up by the cable, which has joined
  /// the others. The ones on the radio take no new streams from here on, and each closes when
  /// the streams it has have ended: nothing that is open is cut.
  private func answeredByCable(_ connection: NWConnection) {
    cableUnanswered = false
    guard links.contains(where: { $0.connection.connection === connection && $0.carrier == .cable }) else { return }
    let radio = links.filter { !$0.isRetiring && $0.carrier == .wireless }
    guard !radio.isEmpty else { return }
    log?("the iPhone answers by the cable: \(radio.count) connection(s) on the radio are let go as their streams end")
    for link in radio {
      retire(link)
    }
    onMoved?()
  }

  /// The try at the cable came to nothing: the connection didn't come up, or the iPhone didn't
  /// answer on it. Nothing was let go for it, so nothing changes, and it is tried again later.
  private func cableFailed() {
    cable = nil
    if !cableUnanswered {
      cableUnanswered = true
      log?("a better path to the iPhone, and it doesn't answer by the cable: staying on the radio")
    }
    seekCableLater()
  }

  /// A connection went by itself: it failed, the iPhone closed it, or it was dropped for being
  /// silent. If it was the one the others were making way for, they are what is left that
  /// works, and they take streams again.
  private func keepWhatIsLeft() {
    guard !links.isEmpty, !links.contains(where: { !$0.isRetiring }) else { return }
    log?("the connection the others were let go for is gone: the \(links.count) there are take streams again")
    for link in links {
      link.isRetiring = false
    }
    seekCableLater()
  }

  // MARK: Connections

  /// Brings up a connection to the iPhone. `byCable` is the try at a better path: it changes
  /// nothing for the sessions if it fails, and says nothing about the key.
  private func attempt(byCable: Bool = false) {
    guard let (connection, key) = connect(missed, byCable) else {
      // Without an iPhone in sight, or with the cable not to be used, there is nothing to try.
      return byCable ? () : failed(nil)
    }
    let id = ObjectIdentifier(connection)
    attempts[id] = connection
    if byCable { cable = id }
    connection.stateUpdateHandler = { [weak self] state in
      guard let self, attempts[id] != nil else { return }
      switch state {
      case .ready:
        missed = 0
        greet(connection, key: key)
      case .failed(let error):
        // A cable that isn't there is no failure worth a line each time it is tried.
        if !byCable {
          PeerTransport.onFailure?("\(connection.endpoint) failed: \(error)")
          missed += 1
          onMissed?()
        }
        failed(connection)
      case .waiting(let error):
        if !byCable { PeerTransport.onFailure?("\(connection.endpoint) waiting: \(error)") }
      case .cancelled:
        failed(connection)
      default:
        break
      }
    }
    connection.betterPathUpdateHandler = { [weak self, weak connection] better in
      guard let self, let connection else { return }
      betterPath(than: connection, better)
    }
    connection.start(queue: queue)
    // An iPhone that went out of range leaves the connection waiting forever, and so does one
    // that refuses the key.
    queue.asyncAfter(deadline: .now() + answerTimeout) { [weak self] in
      guard let self, attempts[id] != nil else { return }
      if connection.state != .ready, !byCable {
        missed += 1
        // Said once a minute at most: while the iPhone is out of reach, every session runs into it.
        if Date().timeIntervalSince(missLogged) > 60 {
          missLogged = Date()
          log?("no connection to the iPhone with key \(key) in \(Int(answerTimeout)) seconds")
        }
      }
      // One that came up and whose greeting went unanswered is as much of a miss.
      if !byCable { onMissed?() }
      failed(connection)
    }
  }

  /// The greeting offers "no authentication", which every iPhone answers with, and multiplexing,
  /// which one that can do it answers with instead.
  private func greet(_ connection: NWConnection, key: String) {
    let id = ObjectIdentifier(connection)
    let greeting: [UInt8] = offersMultiplexing ? [0x05, 0x02, 0x00, PeerTransport.multiplexMethod] : [0x05, 0x01, 0x00]
    connection.send(content: Data(greeting), completion: .contentProcessed { [weak self] error in
      guard let self, attempts[id] != nil else { return }
      guard error == nil else { return ungreeted(connection) }
      connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { [weak self] data, _, _, _ in
        guard let self, attempts[id] != nil else { return }
        let reply = data.map { [UInt8]($0) }
        if reply == [0x05, PeerTransport.multiplexMethod] || reply == [0x05, 0x00] {
          if answeredKey != key { log?("the iPhone answers to key \(key)") }
          answeredKey = key
          onAnswered?(key)
        }
        switch reply {
        case [0x05, PeerTransport.multiplexMethod] where offersMultiplexing:
          attempts[id] = nil
          multiplexed(connection)
        case [0x05, 0x00]:
          attempts[id] = nil
          single(connection)
        default:
          ungreeted(connection)
        }
      }
    })
  }

  /// A connection came up, and went again without the iPhone answering its greeting.
  private func ungreeted(_ connection: NWConnection) {
    if cable != ObjectIdentifier(connection) { onMissed?() }
    failed(connection)
  }

  /// The iPhone multiplexes: the connection carries everyone who was waiting, and whoever comes next.
  private func multiplexed(_ connection: NWConnection) {
    if mode != .multiplexed { log?("the iPhone multiplexes: sessions share connections") }
    mode = .multiplexed
    connection.stateUpdateHandler = nil
    let byCable = cable == ObjectIdentifier(connection)
    if byCable { cable = nil }
    // More than the limit can only come of an iPhone that started multiplexing while every
    // session was making a connection of its own. The one by the cable joins the others even
    // then: it is what they make way for.
    if links.count < Self.limit || byCable { add(connection) } else { connection.cancel() }
    if byCable { answeredByCable(connection) }
    let requests = waiting
    waiting = []
    for request in requests {
      guard let link = leastLoaded() else {
        waiting.append(request)
        continue
      }
      give(request, streamOn: link)
    }
    if !waiting.isEmpty, attempts.isEmpty { attempt() }
  }

  /// The iPhone doesn't multiplex: the connection is one session's own.
  private func single(_ connection: NWConnection) {
    if mode != .single, offersMultiplexing { log?("the iPhone doesn't multiplex: a connection for every session") }
    mode = .single
    connection.stateUpdateHandler = nil
    if cable == ObjectIdentifier(connection) { cable = nil }
    waiting.removeAll { !$0.isWaiting }
    if waiting.isEmpty {
      connection.cancel()
    } else {
      waiting.removeFirst().answer(Way(side: connection, connection: connection, isStream: false))
    }
    // Whoever else was waiting for this answer needs a connection of their own.
    while attempts.count < waiting.count {
      attempt()
      if attempts.isEmpty { break } // the iPhone went out of sight, and they have been told
    }
  }

  /// A connection didn't come up, or the iPhone didn't answer on it. Whoever has no other one to
  /// wait for is told.
  private func failed(_ connection: NWConnection?) {
    if let connection {
      let id = ObjectIdentifier(connection)
      attempts[id] = nil
      connection.stateUpdateHandler = nil
      connection.cancel()
      if cable == id {
        cableFailed()
        // Whoever came to wait on it, because the other connections went meanwhile, gets a
        // connection made the ordinary way.
        waiting.removeAll { !$0.isWaiting }
        if !waiting.isEmpty, attempts.isEmpty { return attempt() }
      }
    }
    waiting.removeAll { !$0.isWaiting }
    while waiting.count > attempts.count {
      waiting.removeFirst().answer(nil)
    }
  }
}

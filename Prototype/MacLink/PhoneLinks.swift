import Foundation
import Network

/// What a session talks to the iPhone through: a stream inside a multiplexed connection, or a
/// connection of its own when the iPhone doesn't multiplex.
protocol PhoneSide: AnyObject {
  /// Mirrors `NWConnection.receive`: delivers between `minimum` and `maximum` bytes, or fewer at the end.
  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, _ isComplete: Bool, Error?) -> Void)
  func write(_ data: Data, completion: @escaping (Error?) -> Void)
  /// Ends the sending side only. A stream can; a connection of its own can't (see `ClientSession`).
  func writeEOF()
  func cancel()
}

extension PeerMuxStream: PhoneSide {}

extension NWConnection: PhoneSide {
  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
    receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, isComplete, error in
      completion(data, isComplete, error)
    }
  }

  func write(_ data: Data, completion: @escaping (Error?) -> Void) {
    send(content: data, completion: .contentProcessed { completion($0) })
  }

  func writeEOF() {}
}

/// The Mac's connections to the iPhone.
///
/// Every connection opens with a greeting that offers multiplexing. An iPhone that takes it up
/// gets a few long-lived connections, and each session is a stream inside one of them: no
/// lookup, no TCP connection and no TLS handshake of its own, which is what made bursts queue.
/// An iPhone from before multiplexing answers the greeting as it always did, and each session
/// gets a connection of its own, as before. Which of the two it is shows with every answer, so
/// an iPhone that is updated, or put back, is followed without anything being restarted.
final class PhoneLinks {
  /// A session's way to the iPhone.
  struct Way {
    let side: PhoneSide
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
    let since = Date()
    /// Takes no new streams, and closes once the ones it has are gone.
    var isRetiring = false
    var idle: DispatchWorkItem?

    init(_ connection: PeerMuxConnection) {
      self.connection = connection
    }

    var load: Int { connection.mux.streamCount }
  }

  /// The most connections kept to the iPhone at once.
  static let limit = 4
  /// Once the least loaded connection carries this many streams, another is opened beside it:
  /// streams on one connection wait for each other's lost packets.
  static let crowd = 8
  /// A connection with no stream on it for this long is closed. The radio stays busy while a
  /// connection is open, so an unused link holds none, as before.
  static let idleTimeout: TimeInterval = 30
  /// How long the iPhone gets to answer a new connection's greeting.
  static let answerTimeout: TimeInterval = 10
  /// A connection is only given up for a better path once it is this old, so paths that keep
  /// changing don't have every stream pay for a new connection.
  static let settleTime: TimeInterval = 30

  private let queue: DispatchQueue
  private let connect: () -> NWConnection?
  private let offersMultiplexing: Bool
  private var mode = Mode.unknown
  private var links: [Link] = []
  /// Connections that are coming up, or whose greeting the iPhone hasn't answered yet.
  private var attempts: [ObjectIdentifier: NWConnection] = [:]
  private var waiting: [Request] = []

  /// Called when anything arrives on a multiplexed connection: the iPhone is there.
  var onHeard: (() -> Void)?
  /// Called with what is worth a line in the log.
  var log: ((String) -> Void)?

  /// Whether sessions are streams inside shared connections.
  var isMultiplexing: Bool { mode == .multiplexed }
  /// How many multiplexed connections are open.
  var connectionCount: Int { links.count }
  /// How many streams are open inside them.
  var streamCount: Int { links.reduce(0) { $0 + $1.load } }

  /// `connect` makes a connection to the iPhone, not yet started, or nil while it isn't in sight.
  /// Without `offersMultiplexing` the greeting is the one from before multiplexing.
  init(queue: DispatchQueue, offersMultiplexing: Bool = true, connect: @escaping () -> NWConnection?) {
    self.queue = queue
    self.offersMultiplexing = offersMultiplexing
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
    let link = Link(muxed)
    links.append(link)
    muxed.onReceive = { [weak self] _ in self?.onHeard?() }
    muxed.onClose = { [weak self, weak link] in
      guard let self, let link else { return }
      link.idle?.cancel()
      links.removeAll { $0 === link }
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
    queue.asyncAfter(deadline: .now() + Self.idleTimeout, execute: idle)
  }

  private func retire(_ link: Link) {
    link.isRetiring = true
    if link.load == 0 { close(link) }
  }

  /// A plugged-in iPhone is better reached by its cable. A connection doesn't move, so it is let
  /// go once its streams have ended, and the next one is made on the better path.
  private func betterPath(than connection: NWConnection) {
    guard let link = links.first(where: { $0.connection.connection === connection }), !link.isRetiring,
          Date().timeIntervalSince(link.since) > Self.settleTime
    else { return }
    log?("a better path to the iPhone: \(connection.endpoint) is let go")
    retire(link)
  }

  private func close(_ link: Link) {
    links.removeAll { $0 === link }
    link.connection.finish()
  }

  // MARK: Connections

  private func attempt() {
    guard let connection = connect() else { return failed(nil) }
    let id = ObjectIdentifier(connection)
    attempts[id] = connection
    connection.stateUpdateHandler = { [weak self] state in
      guard let self, attempts[id] != nil else { return }
      switch state {
      case .ready:
        greet(connection)
      case .failed(let error):
        PeerTransport.onFailure?("\(connection.endpoint) failed: \(error)")
        failed(connection)
      case .waiting(let error):
        PeerTransport.onFailure?("\(connection.endpoint) waiting: \(error)")
      case .cancelled:
        failed(connection)
      default:
        break
      }
    }
    connection.betterPathUpdateHandler = { [weak self, weak connection] better in
      guard let self, let connection, better else { return }
      betterPath(than: connection)
    }
    connection.start(queue: queue)
    // An iPhone that went out of range leaves the connection waiting forever.
    queue.asyncAfter(deadline: .now() + Self.answerTimeout) { [weak self] in
      guard let self, attempts[id] != nil else { return }
      failed(connection)
    }
  }

  /// The greeting offers "no authentication", which every iPhone answers with, and multiplexing,
  /// which one that can do it answers with instead.
  private func greet(_ connection: NWConnection) {
    let id = ObjectIdentifier(connection)
    let greeting: [UInt8] = offersMultiplexing ? [0x05, 0x02, 0x00, PeerTransport.multiplexMethod] : [0x05, 0x01, 0x00]
    connection.send(content: Data(greeting), completion: .contentProcessed { [weak self] error in
      guard let self, attempts[id] != nil else { return }
      guard error == nil else { return failed(connection) }
      connection.receive(minimumIncompleteLength: 2, maximumLength: 2) { [weak self] data, _, _, _ in
        guard let self, attempts[id] != nil else { return }
        switch data.map({ [UInt8]($0) }) {
        case [0x05, PeerTransport.multiplexMethod] where offersMultiplexing:
          attempts[id] = nil
          multiplexed(connection)
        case [0x05, 0x00]:
          attempts[id] = nil
          single(connection)
        default:
          failed(connection)
        }
      }
    })
  }

  /// The iPhone multiplexes: the connection carries everyone who was waiting, and whoever comes next.
  private func multiplexed(_ connection: NWConnection) {
    if mode != .multiplexed { log?("the iPhone multiplexes: sessions share connections") }
    mode = .multiplexed
    connection.stateUpdateHandler = nil
    // More than the limit can only come of an iPhone that started multiplexing while every
    // session was making a connection of its own.
    if links.count < Self.limit { add(connection) } else { connection.cancel() }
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
      attempts[ObjectIdentifier(connection)] = nil
      connection.stateUpdateHandler = nil
      connection.cancel()
    }
    waiting.removeAll { !$0.isWaiting }
    while waiting.count > attempts.count {
      waiting.removeFirst().answer(nil)
    }
  }
}

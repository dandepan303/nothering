import Foundation
import Network
import os
import ProxyCore

/// Lets a Mac reach the proxy with no cable and no shared network. It advertises a Bonjour
/// service on peer-to-peer Wi-Fi and hands what comes in to the proxy, which serves it exactly as
/// it serves a USB client.
///
/// A Mac that can multiplex says so in the greeting that opens a connection (see
/// `PeerTransport.multiplexMethod`). Its connection then stays open and carries many streams,
/// each one a client of the proxy. A Mac that can't gets one session per connection, as before.
final class PeerLink {
  private let serviceType: String
  private let multiplexes: Bool
  private let lock = NSLock()
  private var listening: Listening?

  /// `multiplexes` is off only in tests, to stand in for an iPhone from before multiplexing.
  init(serviceType: String = PeerTransport.serviceType, multiplexes: Bool = true) {
    self.serviceType = serviceType
    self.multiplexes = multiplexes
  }

  /// When a connection, or a stream inside one, last came in over the radio since `start`. One
  /// that came over the cable of a plugged-in iPhone is served as a USB client, so the proxy's
  /// own counts show it.
  func lastWirelessConnection() -> ContinuousClock.Instant? {
    lock.withLock { listening }?.lastWireless()
  }

  /// Listens for the Macs that hold one of `keys`: one for each Mac this iPhone is paired with.
  /// With no key there is nobody to listen for, and nothing is advertised.
  func start(serving server: ProxyServer, keys: [PeerTransport.Key]) {
    let listening = keys.isEmpty ? nil : Listening(keys: keys, serviceType: serviceType, multiplexes: multiplexes, server: server)
    let previous = lock.withLock { () -> Listening? in
      defer { self.listening = listening }
      return self.listening
    }
    previous?.stop()
    listening?.start()
  }

  /// Stops listening. Connections that are multiplexed close once the proxy has let go of their
  /// streams, so what it says as it stops (`ProxyEvent.stopped`) still goes out on them.
  func stop() {
    let previous = lock.withLock { () -> Listening? in
      defer { listening = nil }
      return listening
    }
    previous?.stop()
  }

  /// Cuts every multiplexed connection as a radio dropping out would, for tests.
  func dropConnections() {
    lock.withLock { listening }?.dropConnections()
  }
}

/// The listener and its connections, from one `start` to the `stop` after it. All of it runs on
/// the proxy's queue, where the proxy uses the streams it is handed.
private final class Listening {
  /// How long a connection gets to come up and say what it is.
  private static let arrivalTimeout: TimeInterval = 10
  /// How long connections get to close by themselves after `stop`.
  private static let closingTimeout: TimeInterval = 1

  private let keys: [PeerTransport.Key]
  private let serviceType: String
  private let multiplexes: Bool
  private let server: ProxyServer
  private let queue: DispatchQueue
  private let logger = Logger(subsystem: "app.nothering", category: "peerlink")
  private var listener: NWListener?
  private var running = false
  private var wirelessSeenAt: ContinuousClock.Instant?
  /// Connections that haven't said what they are yet.
  private var arriving: [ObjectIdentifier: NWConnection] = [:]
  private var multiplexed: [ObjectIdentifier: PeerMuxConnection] = [:]

  init(keys: [PeerTransport.Key], serviceType: String, multiplexes: Bool, server: ProxyServer) {
    self.keys = keys
    self.serviceType = serviceType
    self.multiplexes = multiplexes
    self.server = server
    queue = server.queue
    // What goes wrong on a connection is worth a line in the iPhone's log.
    PeerTransport.onFailure = { [logger] message in
      logger.error("\(message, privacy: .public)")
    }
  }

  func lastWireless() -> ContinuousClock.Instant? {
    queue.sync { wirelessSeenAt }
  }

  func start() {
    queue.async { [self] in
      running = true
      listen()
    }
  }

  func stop() {
    queue.async { [self] in
      running = false
      listener?.cancel()
      listener = nil
      for connection in arriving.values {
        connection.cancel()
      }
      arriving.removeAll()
      // The proxy is about to say it stopped and let go of its clients, on this same queue.
      // A connection closes once its streams are gone, behind whatever was written on them.
      for connection in multiplexed.values where connection.mux.streamCount == 0 {
        connection.finish()
      }
      queue.asyncAfter(deadline: .now() + Self.closingTimeout) { [self] in
        for connection in Array(multiplexed.values) {
          connection.close()
        }
      }
    }
  }

  func dropConnections() {
    queue.async { [self] in
      for connection in Array(multiplexed.values) {
        connection.close()
      }
    }
  }

  private func listen() {
    guard running else { return }
    do {
      let listener = try NWListener(using: PeerTransport.listenerParameters(keys: keys))
      // With the service goes which pairings this iPhone holds, so a Mac knows it is meant.
      listener.service = PeerTransport.advertisement(of: keys).map { NWListener.Service(type: serviceType, txtRecord: $0) } ?? NWListener.Service(type: serviceType)
      listener.newConnectionHandler = { [weak self] peer in self?.accept(peer) }
      listener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          logger.info("peer link advertised")
        case .failed(let error):
          logger.error("peer link failed: \(error.localizedDescription, privacy: .public)")
          listener.cancel()
          self.listener = nil
          queue.asyncAfter(deadline: .now() + 3) { self.listen() }
        default:
          break
        }
      }
      listener.start(queue: queue)
      self.listener = listener
    } catch {
      logger.error("peer link didn't start: \(error.localizedDescription, privacy: .public)")
      queue.asyncAfter(deadline: .now() + 3) { self.listen() }
    }
  }

  private func accept(_ peer: NWConnection) {
    guard running else { return peer.cancel() }
    let id = ObjectIdentifier(peer)
    arriving[id] = peer
    peer.stateUpdateHandler = { [weak self] state in
      guard let self, arriving[id] != nil else { return }
      switch state {
      case .ready:
        readGreeting(from: peer)
      case .failed, .cancelled:
        arriving[id] = nil
        peer.cancel()
      default:
        break
      }
    }
    peer.start(queue: queue)
    // A peer that went out of range mid-handshake never reaches a state of its own, and one
    // that connects and says nothing would be kept for good. Checked against the connection
    // itself: by then its place in the table may belong to one that came later.
    queue.asyncAfter(deadline: .now() + Self.arrivalTimeout) { [weak self] in
      guard let self, arriving[id] === peer else { return }
      arriving[id] = nil
      peer.cancel()
    }
  }

  /// The SOCKS5 greeting (version, a count, that many methods) says what the connection is.
  private func readGreeting(from peer: NWConnection) {
    let id = ObjectIdentifier(peer)
    read(2, from: peer) { [self] header in
      guard header[0] == 0x05 else {
        arriving[id] = nil
        return peer.cancel()
      }
      read(Int(header[1]), from: peer) { [self] methods in
        arriving[id] = nil
        peer.stateUpdateHandler = nil
        if multiplexes, methods.contains(PeerTransport.multiplexMethod) {
          multiplex(peer)
        } else {
          // A Mac from before multiplexing: the proxy serves the connection as one session, and
          // answers the greeting itself, so it gets back the part that was read.
          server.serve(whole: peer, alreadyRead: Data(header + methods), link: link(of: peer))
        }
      }
    }
  }

  private func multiplex(_ peer: NWConnection) {
    let id = ObjectIdentifier(peer)
    let connection = PeerMuxConnection(peer, opens: false)
    multiplexed[id] = connection
    connection.mux.onStream = { [weak self] stream in
      guard let self, running else { return stream.cancel() }
      // Each stream is a client of the proxy, and what says a Mac is there: the connection
      // itself stays open, so new connections no longer do.
      server.serve(stream, link: link(of: peer))
    }
    connection.mux.onEmpty = { [weak self, weak connection] in
      guard let self, !running else { return }
      connection?.finish()
    }
    connection.onClose = { [weak self] in
      self?.multiplexed[id] = nil
    }
    peer.send(content: Data([0x05, PeerTransport.multiplexMethod]), completion: .contentProcessed { [weak connection] error in
      if error != nil { connection?.close() }
    })
    connection.start()
  }

  /// What carries a connection: the cable counts as USB, and the radio is noted here, since it
  /// is none of the proxy's own links.
  private func link(of peer: NWConnection) -> ProxyServer.Link? {
    switch PeerTransport.carrier(of: peer) {
    case .cable:
      return .usb
    case .wireless, nil:
      wirelessSeenAt = .now
      return nil
    }
  }

  private func read(_ count: Int, from peer: NWConnection, _ completion: @escaping ([UInt8]) -> Void) {
    guard count > 0 else { return completion([]) }
    let id = ObjectIdentifier(peer)
    peer.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, _ in
      guard let self, arriving[id] != nil else { return }
      guard let data, data.count == count else {
        arriving[id] = nil
        return peer.cancel()
      }
      completion([UInt8](data))
    }
  }
}

extension PeerMuxStream: ByteStream {}

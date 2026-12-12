import Foundation
import Network
import os

/// Lets a Mac reach the proxy with no cable and no shared network. It advertises a Bonjour
/// service on peer-to-peer Wi-Fi and pipes each peer connection to the proxy's own port on
/// loopback, so the proxy serves it exactly as it serves a USB client.
final class PeerLink {
  private let proxyPort: NWEndpoint.Port
  private let secret: String
  private let queue = DispatchQueue(label: "app.nothering.peerlink")
  private let logger = Logger(subsystem: "app.nothering", category: "peerlink")
  private var listener: NWListener?
  private var pipes: [ObjectIdentifier: PeerPipe] = [:]
  private var running = false
  private var state = Snapshot()

  /// What the app needs to tell the links apart. The proxy sees every peer connection on
  /// loopback, where it can't tell one from a USB client's.
  struct Snapshot {
    /// Peer connections handed to the proxy since `start`.
    var accepted = 0
    var wirelessSeenAt: ContinuousClock.Instant?
    var cableSeenAt: ContinuousClock.Instant?
  }

  func snapshot() -> Snapshot {
    queue.sync { state }
  }

  init(proxyPort: UInt16 = 11080, secret: String) {
    self.proxyPort = NWEndpoint.Port(rawValue: proxyPort)!
    self.secret = secret
  }

  func start() {
    queue.async {
      self.running = true
      self.state = Snapshot()
      self.listen()
    }
  }

  func stop() {
    queue.async {
      self.running = false
      self.listener?.cancel()
      self.listener = nil
      for pipe in Array(self.pipes.values) { pipe.close() }
      self.pipes.removeAll()
    }
  }

  private func listen() {
    guard running else { return }
    do {
      let listener = try NWListener(using: PeerTransport.parameters(secret: secret))
      listener.service = NWListener.Service(type: PeerTransport.serviceType)
      listener.newConnectionHandler = { [weak self] peer in self?.accept(peer) }
      listener.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          self.logger.info("peer link advertised")
        case .failed(let error):
          self.logger.error("peer link failed: \(error.localizedDescription, privacy: .public)")
          listener.cancel()
          self.listener = nil
          self.queue.asyncAfter(deadline: .now() + 3) { self.listen() }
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
    let local = NWConnection(host: "127.0.0.1", port: proxyPort, using: .tcp)
    var id: ObjectIdentifier?
    let pipe = PeerPipe(peer, local, queue: queue) { [weak self] in
      if let id { self?.pipes[id] = nil }
    }
    id = ObjectIdentifier(pipe)
    pipes[ObjectIdentifier(pipe)] = pipe
    // Counted before the loopback connection opens, so this never trails the proxy's own count.
    state.accepted += 1
    pipe.onReady = { [weak self] in
      switch PeerTransport.carrier(of: peer) {
      case .wireless: self?.state.wirelessSeenAt = .now
      case .cable: self?.state.cableSeenAt = .now
      case nil: break
      }
    }
    pipe.start()
  }
}

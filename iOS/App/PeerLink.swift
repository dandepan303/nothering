import Foundation
import Network
import os
import ProxyCore

/// Lets a Mac reach the proxy with no cable and no shared network. It advertises a Bonjour
/// service on peer-to-peer Wi-Fi and hands each peer connection to the proxy, which serves it
/// exactly as it serves a USB client.
final class PeerLink {
  private let secret: String
  private let serviceType: String
  private let queue = DispatchQueue(label: "app.nothering.peerlink")
  private let logger = Logger(subsystem: "app.nothering", category: "peerlink")
  private var listener: NWListener?
  private weak var server: ProxyServer?
  private var running = false
  private var wirelessSeenAt: ContinuousClock.Instant?

  init(secret: String, serviceType: String = PeerTransport.serviceType) {
    self.secret = secret
    self.serviceType = serviceType
  }

  /// When a connection last came in over the radio since `start`. One that came over the cable of
  /// a plugged-in iPhone is served as a USB client, so the proxy's own counts show it.
  func lastWirelessConnection() -> ContinuousClock.Instant? {
    queue.sync { wirelessSeenAt }
  }

  func start(serving server: ProxyServer) {
    queue.async {
      self.running = true
      self.server = server
      self.wirelessSeenAt = nil
      self.listen()
    }
  }

  func stop() {
    queue.async {
      self.running = false
      self.listener?.cancel()
      self.listener = nil
      self.server = nil
    }
  }

  private func listen() {
    guard running else { return }
    do {
      let listener = try NWListener(using: PeerTransport.listenerParameters(secret: secret))
      listener.service = NWListener.Service(type: serviceType)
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
    guard let server else { return peer.cancel() }
    server.serve(peer) { [weak self] peer in
      // Runs on the proxy's queue, once the connection is up and what carries it is known.
      switch PeerTransport.carrier(of: peer) {
      case .cable:
        return .usb
      case .wireless, nil:
        self?.queue.async { self?.wirelessSeenAt = .now }
        return nil
      }
    }
  }
}

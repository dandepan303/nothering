import CryptoKit
import Foundation
import Network

/// What the iPhone and the Mac share to talk over peer-to-peer Wi-Fi (AWDL, the radio AirDrop
/// uses): the Bonjour service, the connection parameters, and the byte pipe. The Mac link tool
/// compiles this same file.
enum PeerTransport {
  static let serviceType = "_nothering-p2p._tcp"

  /// Where connection failures are reported, when someone is listening.
  static var onFailure: ((String) -> Void)?
  /// What carries a peer connection: the radio, or the cable of a plugged-in iPhone, whose own
  /// network interface Bonjour also reaches.
  enum Carrier: String {
    case wireless
    case cable
  }

  static func carrier(of connection: NWConnection) -> Carrier? {
    guard let interface = connection.currentPath?.availableInterfaces.first else { return nil }
    if interface.name.hasPrefix("awdl") || interface.type == .wifi { return .wireless }
    return .cable
  }

  /// TCP over peer-to-peer Wi-Fi, wrapped in TLS keyed by a shared secret. The radio is open to
  /// anyone nearby, so only a peer holding the secret gets a connection, and nobody else can read it.
  static func parameters(secret: String, wirelessOnly: Bool = false, cableOnly: Bool = false) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.noDelay = true

    let tls = NWProtocolTLS.Options()
    let label = Data("nothering-p2p".utf8)
    let code = HMAC<SHA256>.authenticationCode(for: label, using: SymmetricKey(data: Data(secret.utf8)))
    let key = code.withUnsafeBytes { DispatchData(bytes: $0) }
    let identity = label.withUnsafeBytes { DispatchData(bytes: $0) }
    sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, key as __DispatchData, identity as __DispatchData)
    sec_protocol_options_append_tls_ciphersuite(
      tls.securityProtocolOptions,
      tls_ciphersuite_t(rawValue: UInt16(TLS_PSK_WITH_AES_128_GCM_SHA256))!
    )

    let parameters = NWParameters(tls: tls, tcp: tcp)
    parameters.includePeerToPeer = !cableOnly
    // A plugged-in iPhone is also reachable over the cable's own network interface.
    if wirelessOnly { parameters.prohibitedInterfaceTypes = [.wiredEthernet] }
    if cableOnly { parameters.prohibitedInterfaceTypes = [.wifi] }
    return parameters
  }
}

/// Copies bytes both ways between two connections until either side ends. Every callback runs on
/// `queue`, so the state needs no lock. A send finishes before the next read starts, so a slow
/// side slows the other instead of filling memory.
final class PeerPipe {
  private let a: NWConnection
  private let b: NWConnection
  private let queue: DispatchQueue
  private var onClose: (() -> Void)?
  private var closed = false
  private var finishedDirections = 0
  private var connectTimeout: DispatchWorkItem?
  /// Called once both ends are connected.
  var onReady: (() -> Void)?
  /// Called with each chunk copied: whether it went from the first connection to the second, and its size.
  var onBytes: ((Bool, Int) -> Void)?

  init(_ a: NWConnection, _ b: NWConnection, queue: DispatchQueue, onClose: @escaping () -> Void) {
    self.a = a
    self.b = b
    self.queue = queue
    self.onClose = onClose
  }

  func start() {
    var ready = 0
    for connection in [a, b] {
      connection.stateUpdateHandler = { [weak self] state in
        guard let self else { return }
        switch state {
        case .ready:
          ready += 1
          if ready == 2 {
            self.connectTimeout?.cancel()
            self.onReady?()
            self.pump(from: self.a, to: self.b)
            self.pump(from: self.b, to: self.a)
          }
        case .failed(let error):
          PeerTransport.onFailure?("\(connection.endpoint) failed: \(error)")
          self.close()
        case .waiting(let error):
          PeerTransport.onFailure?("\(connection.endpoint) waiting: \(error)")
        case .cancelled:
          self.close()
        default:
          break
        }
      }
      connection.start(queue: queue)
    }
    // A peer that went out of range leaves the connection waiting forever.
    let timeout = DispatchWorkItem { [weak self] in self?.close() }
    connectTimeout = timeout
    queue.asyncAfter(deadline: .now() + 10, execute: timeout)
  }

  func close() {
    guard !closed else { return }
    closed = true
    connectTimeout?.cancel()
    a.cancel()
    b.cancel()
    onClose?()
    onClose = nil
  }

  private func pump(from source: NWConnection, to sink: NWConnection) {
    source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
      guard let self, !self.closed else { return }
      if let data, !data.isEmpty {
        self.onBytes?(source === self.a, data.count)
        sink.send(content: data, completion: .contentProcessed { [weak self] sendError in
          guard let self, !self.closed else { return }
          if sendError != nil || error != nil {
            self.close()
          } else if isComplete {
            self.finish(sink)
          } else {
            self.pump(from: source, to: sink)
          }
        })
      } else if error != nil {
        self.close()
      } else if isComplete {
        self.finish(sink)
      } else {
        self.pump(from: source, to: sink)
      }
    }
  }

  /// One direction reached its end: pass that on, and close once both have.
  private func finish(_ sink: NWConnection) {
    sink.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    finishedDirections += 1
    if finishedDirections == 2 { close() }
  }
}

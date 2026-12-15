import CryptoKit
import Foundation
import Network

/// What the iPhone and the Mac share to talk over peer-to-peer Wi-Fi (AWDL, the radio AirDrop
/// uses): the Bonjour service and the connection parameters. The Mac link tool compiles this
/// same file.
enum PeerTransport {
  static let serviceType = "_nothering-p2p._tcp"
  /// The SOCKS5 method a Mac offers in the greeting that opens a connection, beside "no
  /// authentication" (0x00), when it can multiplex. An iPhone that can too answers with it, and
  /// the connection carries `PeerMux` frames from then on; one that can't answers 0x00 as it
  /// always did, and the connection is a single session.
  static let multiplexMethod: UInt8 = 0x80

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
    // A peer that walked out of range sends no FIN. Probing after 5 idle seconds, every 5 seconds,
    // three times, drops it in about 20 seconds; the system's own interval and count take 10 minutes.
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.keepaliveInterval = 5
    tcp.keepaliveCount = 3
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

  /// The iPhone's listening end. The proxy itself only takes clients from loopback and the hotspot;
  /// this at least stays off the cellular interface, where no Mac of ours can be.
  static func listenerParameters(secret: String) -> NWParameters {
    let parameters = parameters(secret: secret)
    parameters.prohibitedInterfaceTypes = [.cellular]
    return parameters
  }

  /// Every proxied connection holds two sockets, and a process starts out allowed 256 open files,
  /// which a browser's burst of connections runs through. Raises the limit as far as it goes.
  static func raiseFileLimit() {
    var limit = rlimit()
    guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return }
    for wanted in [rlim_t(OPEN_MAX), 4096, 1024] where wanted > limit.rlim_cur && wanted <= limit.rlim_max {
      var raised = limit
      raised.rlim_cur = wanted
      if setrlimit(RLIMIT_NOFILE, &raised) == 0 { return }
    }
  }
}

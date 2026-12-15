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

  /// A key for the TLS between the two: what the handshake calls it, and the key itself.
  struct Key: Equatable {
    let identity: Data
    let presharedKey: Data
    /// The ID of the pairing it belongs to. Nil for the secret from before pairing.
    let id: String?

    /// What to call it where it shows: its pairing's ID, or "old".
    var label: String { id ?? "old" }

    init(identity: Data, presharedKey: Data, id: String?) {
      self.identity = identity
      self.presharedKey = presharedKey
      self.id = id
    }

    /// The key of a pairing, named by the pairing's ID.
    init(_ pairing: PeerPairing) {
      identity = pairing.identity
      presharedKey = pairing.presharedKey
      id = pairing.id
    }

    /// The key from before pairing: one secret, compiled into the iPhone app and carried inside
    /// the Mac app. A Mac that was set up then still holds it, and uses it with an iPhone still
    /// on that build (see `keys(inFile:)`). The iPhone app no longer takes it.
    init(oldSecret: String) {
      let label = Data("nothering-p2p".utf8)
      identity = label
      presharedKey = Data(HMAC<SHA256>.authenticationCode(for: label, using: SymmetricKey(data: Data(oldSecret.utf8))))
      id = nil
    }
  }

  // MARK: What the iPhone says about its keys

  /// The iPhone advertises, beside its service, the IDs of the pairings it holds (they are no
  /// secret: TLS sends a key's ID in the clear). A Mac then knows before it connects whether an
  /// iPhone in sight is one it is paired with, and which of its keys to use: a refused key shows
  /// up late, or not at all, on a connection to a Bonjour service, which goes on to try the
  /// service's other addresses.
  static let keysField = "keys"

  /// What goes out with the service. Nil with no pairing to name, which is also what the build
  /// from before pairing advertised: nothing.
  static func advertisement(of keys: [Key]) -> NWTXTRecord? {
    let ids = keys.compactMap(\.id)
    return ids.isEmpty ? nil : NWTXTRecord([keysField: ids.joined(separator: ",")])
  }

  /// The pairings an iPhone in sight says it holds. Nil when it says nothing: an iPhone on the
  /// build from before pairing, or one whose record hasn't arrived.
  static func advertisedIDs(in metadata: NWBrowser.Result.Metadata) -> [String]? {
    guard case .bonjour(let record) = metadata, let ids = record[keysField] else { return nil }
    return ids.split(separator: ",").map(String.init)
  }

  /// Which of a Mac's keys (by their place in `keys`) to try with an iPhone that advertises
  /// `advertised`, likeliest first. Empty when the iPhone is paired, and not with this Mac.
  static func candidates(among keys: [Key], for advertised: [String]?) -> [Int] {
    guard let advertised else {
      // It says nothing, as the build from before pairing does: the secret from then, if this Mac
      // has one. Its pairings come after, in case it is a paired iPhone whose record is late.
      return keys.indices.filter { keys[$0].id == nil } + keys.indices.filter { keys[$0].id != nil }
    }
    return keys.indices.filter { keys[$0].id.map(advertised.contains) ?? false }
  }

  /// The keys in the Mac's key file, in its order: a pairing's code on a line of its own, and
  /// below it, on a Mac set up before pairing, the old secret. The link tries them in turn, so
  /// such a Mac keeps reaching an iPhone still on the old build until the iPhone is paired.
  /// `unreadable` counts lines that look like a pairing and aren't one.
  static func keys(inFile text: String) -> (keys: [Key], unreadable: Int) {
    var keys: [Key] = []
    var unreadable = 0
    for line in text.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) where !line.isEmpty {
      if line.hasPrefix(PeerPairing.scheme + ":") {
        if let pairing = try? PeerPairing(code: line) { keys.append(Key(pairing)) } else { unreadable += 1 }
      } else {
        keys.append(Key(oldSecret: line))
      }
    }
    return (keys, unreadable)
  }

  /// TCP over peer-to-peer Wi-Fi, wrapped in TLS with a pre-shared key. The radio is open to
  /// anyone nearby, so only a peer holding a key gets a connection, and nobody else can read it.
  /// The Mac connects with one key; the iPhone listens with every key it has, and the identity
  /// in the handshake says which one a Mac is using.
  static func parameters(keys: [Key], wirelessOnly: Bool = false, cableOnly: Bool = false) -> NWParameters {
    let tcp = NWProtocolTCP.Options()
    // A peer that walked out of range sends no FIN. Probing after 5 idle seconds, every 5 seconds,
    // three times, drops it in about 20 seconds; the system's own interval and count take 10 minutes.
    tcp.enableKeepalive = true
    tcp.keepaliveIdle = 5
    tcp.keepaliveInterval = 5
    tcp.keepaliveCount = 3
    tcp.noDelay = true

    let tls = NWProtocolTLS.Options()
    for key in keys {
      let presharedKey = key.presharedKey.withUnsafeBytes { DispatchData(bytes: $0) }
      let identity = key.identity.withUnsafeBytes { DispatchData(bytes: $0) }
      sec_protocol_options_add_pre_shared_key(tls.securityProtocolOptions, presharedKey as __DispatchData, identity as __DispatchData)
    }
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
  static func listenerParameters(keys: [Key]) -> NWParameters {
    let parameters = parameters(keys: keys)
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

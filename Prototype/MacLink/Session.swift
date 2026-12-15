import Darwin
import Foundation
import Network

/// One local client (an app's SOCKS5 connection, in practice sing-box's) and its way to the
/// iPhone's proxy: a stream inside a multiplexed connection, or, with an iPhone from before
/// multiplexing, a connection of its own (see `PhoneLinks`).
///
/// TCP is passed straight through: the client's CONNECT goes to the iPhone as it is.
///
/// UDP needs translating (see `DatagramTranslation`): the client's datagrams, on a UDP port of
/// its own, become frames inside the stream to the iPhone, and back.
///
/// The greeting is only answered once the iPhone has answered its own, so a client that gets
/// "05 00" back knows the iPhone's proxy is really there.
final class ClientSession {
  /// How long the iPhone gets to answer the greeting.
  private static let greetingTimeout: TimeInterval = 10
  /// How long an iPhone that doesn't multiplex may stay quiet, once the client has finished
  /// sending, before the session closes.
  private static let quietAfterClientEnd: TimeInterval = 2
  /// Datagrams waiting to go to the iPhone, beyond which new ones are dropped, as a full queue
  /// would: a client that sends faster than the link carries would otherwise fill memory.
  private static let datagramBacklogLimit = 512 * 1024

  private let client: NWConnection
  private let links: PhoneLinks
  private var request: PhoneLinks.Request?
  private var peer: PhoneSide?
  /// Whether the iPhone side is a stream, which ends one way, or a connection of the session's
  /// own, which doesn't (see `clientEnded`).
  private var isStream = false
  private let queue: DispatchQueue
  private var onClose: (() -> Void)?
  private var isClosed = false
  private var clientHasEnded = false
  private var phoneHasEnded = false
  private var quiet: DispatchWorkItem?
  private var timeout: DispatchWorkItem?

  private var clientGreeted = false
  private var phoneGreeted = false
  private var greeted = false

  // UDP association
  private var udpSocket: Int32 = -1
  private var udpSource: DispatchSourceRead?
  private var udpClient: sockaddr_in?
  private var datagramBacklog = 0

  /// Whether the iPhone has yet to answer.
  var isPending: Bool { !phoneGreeted }
  /// Called once the iPhone has answered, with the connection that carries the session.
  var onReady: ((NWConnection) -> Void)?
  /// Called with each chunk relayed: whether it went towards the iPhone, and its size.
  var onBytes: ((Bool, Int) -> Void)?

  init(client: NWConnection, links: PhoneLinks, queue: DispatchQueue, onClose: @escaping () -> Void) {
    self.client = client
    self.links = links
    self.queue = queue
    self.onClose = onClose
  }

  func start() {
    client.stateUpdateHandler = { [weak self] state in
      switch state {
      case .ready: self?.readClientGreeting()
      case .failed, .cancelled: self?.close()
      default: break
      }
    }
    client.start(queue: queue)
    // An iPhone that went out of range never answers.
    let timeout = DispatchWorkItem { [weak self] in
      guard let self, !self.greeted else { return }
      self.close()
    }
    self.timeout = timeout
    queue.asyncAfter(deadline: .now() + Self.greetingTimeout, execute: timeout)
    request = links.open { [weak self] way in
      guard let self, !self.isClosed else {
        way?.side.cancel()
        return
      }
      guard let way else { return self.close() }
      self.peer = way.side
      self.isStream = way.isStream
      if way.isStream {
        // A stream is new to the iPhone's proxy, which expects a greeting on it as on a connection.
        self.greetPhone(way)
      } else {
        // The connection is this session's own, and the iPhone has answered the greeting on it.
        way.connection.stateUpdateHandler = { [weak self] state in
          switch state {
          case .failed, .cancelled: self?.close()
          default: break
          }
        }
        self.phoneAnswered(way)
      }
    }
  }

  func close() {
    guard !isClosed else { return }
    isClosed = true
    timeout?.cancel()
    quiet?.cancel()
    udpSource?.cancel() // closes the socket
    udpSource = nil
    request?.cancel()
    client.cancel()
    // A stream that hasn't ended both ways is reset, which is what tells the iPhone.
    peer?.cancel()
    onClose?()
    onClose = nil
  }

  // MARK: Greeting

  private func readClientGreeting() {
    readClient(2) { [self] header in
      guard header[0] == 0x05 else { return close() }
      readClient(Int(header[1])) { [self] methods in
        guard methods.contains(0x00) else {
          return client.send(content: Data([0x05, 0xFF]), completion: .contentProcessed { [weak self] _ in self?.close() })
        }
        clientGreeted = true
        answerGreeting()
      }
    }
  }

  private func greetPhone(_ way: PhoneLinks.Way) {
    sendPhone([0x05, 0x01, 0x00]) { [self] in
      readPhone(2) { [self] reply in
        guard reply == [0x05, 0x00] else { return close() }
        phoneAnswered(way)
      }
    }
  }

  private func phoneAnswered(_ way: PhoneLinks.Way) {
    phoneGreeted = true
    onReady?(way.connection)
    answerGreeting()
  }

  private func answerGreeting() {
    guard clientGreeted, phoneGreeted, !greeted else { return }
    greeted = true
    timeout?.cancel()
    sendClient([0x05, 0x00]) { [self] in readRequest() }
  }

  // MARK: Request

  private func readRequest() {
    readClient(4) { [self] header in
      guard header[0] == 0x05 else { return close() }
      let rest: (@escaping ([UInt8]) -> Void) -> Void = { [self] done in
        switch header[3] {
        case 0x01: readClient(6, done)
        case 0x04: readClient(18, done)
        case 0x03:
          readClient(1) { [self] length in
            readClient(Int(length[0]) + 2) { done(length + $0) }
          }
        default:
          reply(0x08) // address type not supported
        }
      }
      rest { [self] address in
        // The greeting is only answered once the iPhone has, so there is a way to it by now.
        guard let peer else { return close() }
        if header[1] == 0x03 {
          associate(peer)
        } else {
          // CONNECT, and anything else the iPhone's proxy knows: hand it over as it came.
          sendPhone(header + address) { [self] in
            pumpToPhone(peer)
            pumpToClient(peer)
          }
        }
      }
    }
  }

  private func reply(_ code: UInt8, port: UInt16 = 0, then next: (() -> Void)? = nil) {
    let address: [UInt8] = code == 0 ? [127, 0, 0, 1] : [0, 0, 0, 0]
    sendClient([0x05, code, 0x00, 0x01] + address + [UInt8(port >> 8), UInt8(port & 0xFF)]) { [self] in
      if let next { next() } else { close() }
    }
  }

  // MARK: TCP

  private func pumpToPhone(_ peer: PhoneSide) {
    client.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
      guard let self, !self.isClosed else { return }
      if let data, !data.isEmpty {
        self.onBytes?(true, data.count)
        // A stream takes the write when the iPhone has room for it, which is what keeps one
        // fast upload from filling the connection it shares.
        peer.write(data) { [weak self] writeError in
          guard let self, !self.isClosed else { return }
          if writeError != nil || error != nil {
            self.close()
          } else if isComplete {
            self.clientEnded()
          } else {
            self.pumpToPhone(peer)
          }
        }
      } else if error != nil {
        self.close()
      } else if isComplete {
        self.clientEnded()
      } else {
        self.pumpToPhone(peer)
      }
    }
  }

  private func pumpToClient(_ peer: PhoneSide) {
    peer.read(minimum: 1, maximum: 65536) { [weak self] data, isComplete, error in
      guard let self, !self.isClosed else { return }
      if let data, !data.isEmpty {
        self.onBytes?(false, data.count)
        if self.clientHasEnded, !self.isStream { self.closeOnceQuiet() }
        self.client.send(content: data, completion: .contentProcessed { [weak self] sendError in
          guard let self, !self.isClosed else { return }
          if sendError != nil || error != nil {
            self.close()
          } else if isComplete {
            self.phoneEnded()
          } else {
            self.pumpToClient(peer)
          }
        })
      } else if error != nil {
        self.close()
      } else if isComplete {
        self.phoneEnded()
      } else {
        self.pumpToClient(peer)
      }
    }
  }

  /// The client has finished sending.
  ///
  /// A stream says so to the iPhone, and goes on carrying what the far server still has to say:
  /// a client that finishes sending and only then expects an answer gets it.
  ///
  /// A connection of the session's own (an iPhone from before multiplexing) can't say so. It is
  /// TLS, which Network.framework doesn't end one way only: an end sent on it never arrives. So
  /// what the iPhone is still sending is let through, and once it has been quiet for a while the
  /// session closes, which is what tells the iPhone.
  private func clientEnded() {
    clientHasEnded = true
    if isStream {
      peer?.writeEOF()
      if phoneHasEnded { close() }
    } else {
      closeOnceQuiet()
    }
  }

  /// The iPhone's side has finished: the far server closed. The client is told. On a stream it
  /// may still be sending; a connection of the session's own is gone altogether by now.
  private func phoneEnded() {
    phoneHasEnded = true
    client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
      guard let self else { return }
      if !self.isStream || self.clientHasEnded { self.close() }
    })
  }

  /// Closes the session unless the iPhone sends something first.
  private func closeOnceQuiet() {
    quiet?.cancel()
    let quiet = DispatchWorkItem { [weak self] in self?.close() }
    self.quiet = quiet
    queue.asyncAfter(deadline: .now() + Self.quietAfterClientEnd, execute: quiet)
  }

  // MARK: UDP

  private func associate(_ peer: PhoneSide) {
    // A UDP port on loopback for this client's datagrams.
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    guard fd >= 0 else { return reply(0x01) }
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, length) }
    }
    let named = withUnsafeMutablePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
    }
    guard bound == 0, named == 0 else {
      Darwin.close(fd)
      return reply(0x01)
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
    var size: Int32 = 1 << 20
    setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    let port = UInt16(bigEndian: address.sin_port)
    udpSocket = fd
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
    source.setCancelHandler { Darwin.close(fd) }
    udpSource = source

    // Ask the iPhone for a framed-UDP session (the address in the request is ignored).
    sendPhone(DatagramTranslation.request) { [self] in
      readPhone(10) { [self] answer in
        guard answer[1] == 0x00 else { return reply(answer[1]) }
        reply(0x00, port: port) { [self] in
          source.setEventHandler { [weak self] in self?.readDatagrams(to: peer) }
          source.resume()
          readFrame(from: peer)
          watchClient()
        }
      }
    }
  }

  /// Datagrams from the client, on to the iPhone as frames.
  private func readDatagrams(to peer: PhoneSide) {
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
      var from = sockaddr_in()
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let count = withUnsafeMutablePointer(to: &from) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udpSocket, &buffer, buffer.count, 0, $0, &length) }
      }
      guard count > 0 else { return }
      guard let frame = DatagramTranslation.frame(fromDatagram: buffer[..<count]) else { continue }
      udpClient = from
      guard datagramBacklog + frame.count <= Self.datagramBacklogLimit else { continue }
      datagramBacklog += frame.count
      onBytes?(true, frame.count - 2)
      // On a stream this waits for the iPhone to have room, and the limit above drops what
      // piles up meanwhile.
      peer.write(Data(frame)) { [weak self] error in
        self?.datagramBacklog -= frame.count
        if error != nil { self?.close() }
      }
    }
  }

  /// Frames from the iPhone, back to the client as datagrams.
  private func readFrame(from peer: PhoneSide) {
    readPhone(2) { [self] prefix in
      readPhone(DatagramTranslation.bodyLength(prefix)) { [self] body in
        if var to = udpClient {
          onBytes?(false, body.count)
          let datagram = DatagramTranslation.datagram(fromFrameBody: body)
          _ = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
              sendto(udpSocket, datagram, datagram.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
          }
        }
        readFrame(from: peer)
      }
    }
  }

  /// The association lasts as long as the client keeps its TCP connection open.
  private func watchClient() {
    client.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
      guard let self, !self.isClosed else { return }
      if isComplete || error != nil { self.close() } else { self.watchClient() }
    }
  }

  // MARK: Reading and writing whole messages

  private func readClient(_ count: Int, _ completion: @escaping ([UInt8]) -> Void) {
    guard count > 0 else { return completion([]) }
    client.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, _ in
      guard let self, !self.isClosed else { return }
      guard let data, data.count == count else { return self.close() }
      completion([UInt8](data))
    }
  }

  private func sendClient(_ bytes: [UInt8], then next: @escaping () -> Void) {
    client.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
      guard let self, !self.isClosed else { return }
      error == nil ? next() : self.close()
    })
  }

  private func readPhone(_ count: Int, _ completion: @escaping ([UInt8]) -> Void) {
    guard count > 0 else { return completion([]) }
    peer?.read(minimum: count, maximum: count) { [weak self] data, _, _ in
      guard let self, !self.isClosed else { return }
      guard let data, data.count == count else { return self.close() }
      completion([UInt8](data))
    }
  }

  private func sendPhone(_ bytes: [UInt8], then next: @escaping () -> Void) {
    peer?.write(Data(bytes)) { [weak self] error in
      guard let self, !self.isClosed else { return }
      error == nil ? next() : self.close()
    }
  }
}

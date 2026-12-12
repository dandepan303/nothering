import Darwin
import Foundation
import Network

/// One local client (an app's SOCKS5 connection, in practice sing-box's) and its connection to the
/// iPhone's proxy.
///
/// TCP is passed straight through: the client's CONNECT goes to the iPhone as it is.
///
/// UDP needs translating. Clients ask for it the standard way (UDP ASSOCIATE, datagrams on a UDP
/// port), but the links to the iPhone only carry streams, so its proxy takes UDP inside the TCP
/// connection instead: Nothering's command 0x83, one length-prefixed frame per datagram. A SOCKS5
/// datagram and one of those frames carry the same thing (address type, address, port, payload),
/// so translating is trading the datagram's 3-byte header for the frame's 2-byte length, and back.
///
/// The greeting is only answered once the iPhone has answered its own, so a client that gets
/// "05 00" back knows the iPhone's proxy is really there.
final class ClientSession {
  private let client: NWConnection
  private let peer: NWConnection
  private let queue: DispatchQueue
  private var onClose: (() -> Void)?
  private var closed = false
  private var finishedDirections = 0
  private var timeout: DispatchWorkItem?

  private var clientGreeted = false
  private var phoneGreeted = false
  private var greeted = false

  // UDP association
  private var udpSocket: Int32 = -1
  private var udpSource: DispatchSourceRead?
  private var udpClient: sockaddr_in?

  /// Called once the iPhone has answered, with the connection to it.
  var onReady: ((NWConnection) -> Void)?
  /// Called with each chunk relayed: whether it went towards the iPhone, and its size.
  var onBytes: ((Bool, Int) -> Void)?

  init(client: NWConnection, peer: NWConnection, queue: DispatchQueue, onClose: @escaping () -> Void) {
    self.client = client
    self.peer = peer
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
    peer.stateUpdateHandler = { [weak self] state in
      guard let self else { return }
      switch state {
      case .ready:
        self.greetPhone()
      case .failed(let error):
        PeerTransport.onFailure?("\(self.peer.endpoint) failed: \(error)")
        self.close()
      case .waiting(let error):
        PeerTransport.onFailure?("\(self.peer.endpoint) waiting: \(error)")
      case .cancelled:
        self.close()
      default:
        break
      }
    }
    client.start(queue: queue)
    peer.start(queue: queue)
    // An iPhone that went out of range leaves the connection waiting forever.
    let timeout = DispatchWorkItem { [weak self] in
      guard let self, !self.greeted else { return }
      self.close()
    }
    self.timeout = timeout
    queue.asyncAfter(deadline: .now() + 10, execute: timeout)
  }

  func close() {
    guard !closed else { return }
    closed = true
    timeout?.cancel()
    udpSource?.cancel() // closes the socket
    udpSource = nil
    client.cancel()
    peer.cancel()
    onClose?()
    onClose = nil
  }

  // MARK: Greeting

  private func readClientGreeting() {
    read(client, 2) { [self] header in
      guard header[0] == 0x05 else { return close() }
      read(client, Int(header[1])) { [self] methods in
        guard methods.contains(0x00) else {
          return client.send(content: Data([0x05, 0xFF]), completion: .contentProcessed { [weak self] _ in self?.close() })
        }
        clientGreeted = true
        answerGreeting()
      }
    }
  }

  private func greetPhone() {
    send(peer, [0x05, 0x01, 0x00]) { [self] in
      read(peer, 2) { [self] reply in
        guard reply == [0x05, 0x00] else { return close() }
        phoneGreeted = true
        onReady?(peer)
        answerGreeting()
      }
    }
  }

  private func answerGreeting() {
    guard clientGreeted, phoneGreeted, !greeted else { return }
    greeted = true
    timeout?.cancel()
    send(client, [0x05, 0x00]) { [self] in readRequest() }
  }

  // MARK: Request

  private func readRequest() {
    read(client, 4) { [self] header in
      guard header[0] == 0x05 else { return close() }
      let rest: (@escaping ([UInt8]) -> Void) -> Void = { [self] done in
        switch header[3] {
        case 0x01: read(client, 6, done)
        case 0x04: read(client, 18, done)
        case 0x03:
          read(client, 1) { [self] length in
            read(client, Int(length[0]) + 2) { done(length + $0) }
          }
        default:
          reply(0x08) // address type not supported
        }
      }
      rest { [self] address in
        if header[1] == 0x03 {
          associate()
        } else {
          // CONNECT, and anything else the iPhone's proxy knows: hand it over as it came.
          send(peer, header + address) { [self] in
            pump(from: client, to: peer, towardsPhone: true)
            pump(from: peer, to: client, towardsPhone: false)
          }
        }
      }
    }
  }

  private func reply(_ code: UInt8, port: UInt16 = 0, then next: (() -> Void)? = nil) {
    let address: [UInt8] = code == 0 ? [127, 0, 0, 1] : [0, 0, 0, 0]
    send(client, [0x05, code, 0x00, 0x01] + address + [UInt8(port >> 8), UInt8(port & 0xFF)]) { [self] in
      if let next { next() } else { close() }
    }
  }

  // MARK: TCP

  private func pump(from source: NWConnection, to sink: NWConnection, towardsPhone: Bool) {
    source.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
      guard let self, !self.closed else { return }
      if let data, !data.isEmpty {
        self.onBytes?(towardsPhone, data.count)
        sink.send(content: data, completion: .contentProcessed { [weak self] sendError in
          guard let self, !self.closed else { return }
          if sendError != nil || error != nil {
            self.close()
          } else if isComplete {
            self.finish(sink)
          } else {
            self.pump(from: source, to: sink, towardsPhone: towardsPhone)
          }
        })
      } else if error != nil {
        self.close()
      } else if isComplete {
        self.finish(sink)
      } else {
        self.pump(from: source, to: sink, towardsPhone: towardsPhone)
      }
    }
  }

  /// One direction reached its end: pass that on, and close once both have.
  private func finish(_ sink: NWConnection) {
    sink.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in })
    finishedDirections += 1
    if finishedDirections == 2 { close() }
  }

  // MARK: UDP

  private func associate() {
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
    send(peer, [0x05, 0x83, 0x00, 0x01, 0, 0, 0, 0, 0, 0]) { [self] in
      read(peer, 10) { [self] answer in
        guard answer[1] == 0x00 else { return reply(answer[1]) }
        reply(0x00, port: port) { [self] in
          source.setEventHandler { [weak self] in self?.readDatagrams() }
          source.resume()
          readFrame()
          watchClient()
        }
      }
    }
  }

  /// Datagrams from the client: "RSV RSV FRAG | ATYP address port payload". Fragments aren't supported.
  private func readDatagrams() {
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
      var from = sockaddr_in()
      var length = socklen_t(MemoryLayout<sockaddr_in>.size)
      let count = withUnsafeMutablePointer(to: &from) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(udpSocket, &buffer, buffer.count, 0, $0, &length) }
      }
      guard count > 0 else { return }
      guard count > 7, buffer[2] == 0x00 else { continue }
      udpClient = from
      let body = buffer[3..<count]
      guard body.count <= Int(UInt16.max) else { continue }
      onBytes?(true, body.count)
      peer.send(content: Data([UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body), completion: .contentProcessed { [weak self] error in
        if error != nil { self?.close() }
      })
    }
  }

  /// Frames from the iPhone: "length | ATYP address port payload", back to the client as datagrams.
  private func readFrame() {
    read(peer, 2) { [self] header in
      read(peer, Int(header[0]) << 8 | Int(header[1])) { [self] body in
        if var to = udpClient {
          onBytes?(false, body.count)
          let datagram = [0x00, 0x00, 0x00] + body
          _ = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
              sendto(udpSocket, datagram, datagram.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
          }
        }
        readFrame()
      }
    }
  }

  /// The association lasts as long as the client keeps its TCP connection open.
  private func watchClient() {
    client.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, isComplete, error in
      guard let self, !self.closed else { return }
      if isComplete || error != nil { self.close() } else { self.watchClient() }
    }
  }

  // MARK: Reading and writing whole messages

  private func read(_ connection: NWConnection, _ count: Int, _ completion: @escaping ([UInt8]) -> Void) {
    guard count > 0 else { return completion([]) }
    connection.receive(minimumIncompleteLength: count, maximumLength: count) { [weak self] data, _, _, _ in
      guard let self, !self.closed else { return }
      guard let data, data.count == count else { return self.close() }
      completion([UInt8](data))
    }
  }

  private func send(_ connection: NWConnection, _ bytes: [UInt8], then next: @escaping () -> Void) {
    connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
      guard let self, !self.closed else { return }
      error == nil ? next() : self.close()
    })
  }
}

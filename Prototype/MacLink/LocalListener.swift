import Darwin
import Foundation

/// The link's local port, on loopback only, as a plain socket.
///
/// The system holds at most 128 connections that a listener hasn't accepted yet, and refuses the
/// rest. An `NWListener` took them up slower than a burst makes them, so past a few hundred at
/// once some were refused. This takes every waiting one the moment the socket says there are
/// any, on a queue of its own, and hands each on as a file descriptor.
final class LocalListener {
  struct Failure: Error, CustomStringConvertible {
    let description: String

    init(_ operation: String) {
      description = "\(operation): \(String(cString: strerror(errno)))"
    }
  }

  private let source: DispatchSourceRead

  /// `onAccept` gets each client's socket, on the listener's own queue.
  init(port: UInt16, onAccept: @escaping (Int32) -> Void) throws {
    let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
    guard fd >= 0 else { throw Failure("socket") }
    var on: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    address.sin_port = port.bigEndian
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    guard bound == 0, listen(fd, 128) == 0 else {
      let failure = Failure(bound == 0 ? "listen" : "bind")
      Darwin.close(fd)
      throw failure
    }
    _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)

    source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: DispatchQueue(label: "nothering.p2p.link.accept"))
    source.setEventHandler {
      while true {
        let client = accept(fd, nil, nil)
        guard client >= 0 else { return }
        var on: Int32 = 1
        setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
        onAccept(client)
      }
    }
    source.setCancelHandler { Darwin.close(fd) }
    source.resume()
  }
}

import Darwin
import Foundation

/// The link's local port, on loopback only, as a plain socket.
///
/// The system holds at most 128 connections that a listener hasn't accepted yet, and refuses the
/// rest. An `NWListener` took them up slower than a burst makes them, so past a few hundred at
/// once some were refused. This takes every waiting one the moment the socket says there are
/// any, on a queue of its own, and hands each on as a file descriptor.
///
/// A client that can't be taken (the process has no file descriptor left for it, most likely)
/// is dropped by the system then and there: its connection is closed, and the next one is
/// looked at. That used to go unsaid. It is reported, so that the log shows it.
final class LocalListener {
  struct Failure: Error, CustomStringConvertible {
    let description: String

    init(_ operation: String) {
      description = "\(operation): \(String(cString: strerror(errno)))"
    }
  }

  private let source: DispatchSourceRead

  /// `onAccept` gets each client's socket, and `onFailure` what went wrong (errno) when one
  /// couldn't be taken, both on the listener's own queue.
  init(port: UInt16, onAccept: @escaping (Int32) -> Void, onFailure: @escaping (Int32) -> Void = { _ in }) throws {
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
      // At most as many failures in a row as the system's queue holds: something that failed
      // every time, without taking a client off it, would otherwise never let go.
      var failures = 0
      while failures <= 128 {
        let client = accept(fd, nil, nil)
        if client >= 0 {
          var on: Int32 = 1
          setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &on, socklen_t(MemoryLayout<Int32>.size))
          onAccept(client)
          continue
        }
        switch errno {
        case EAGAIN:
          return // every waiting client has been taken
        case EINTR, ECONNABORTED:
          continue // nothing lost: a signal, or a client that left before it was taken
        case let code:
          // The system has dropped that client. The ones behind it are still looked at.
          failures += 1
          onFailure(code)
        }
      }
    }
    source.setCancelHandler { Darwin.close(fd) }
    source.resume()
  }

  /// Stops listening. (The link never does: the checks do.)
  func stop() {
    source.cancel()
  }
}

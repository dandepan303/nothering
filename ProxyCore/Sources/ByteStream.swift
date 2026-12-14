import Foundation
import Network

/// Minimal bidirectional byte stream used by the relay, so the client side can be a raw socket
/// while the upstream side stays an `NWConnection`.
protocol ByteStream: AnyObject {
  /// Mirrors `NWConnection.receive`: delivers between `minimum` and `maximum` bytes, or fewer at EOF.
  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, _ isComplete: Bool, Error?) -> Void)
  func write(_ data: Data, completion: @escaping (Error?) -> Void)
  /// Half-closes the write side once all pending writes are flushed.
  func writeEOF()
  func cancel()
}

extension NWConnection: ByteStream {
  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
    receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, isComplete, error in
      completion(data, isComplete, error)
    }
  }

  func write(_ data: Data, completion: @escaping (Error?) -> Void) {
    send(content: data, completion: .contentProcessed { completion($0) })
  }

  func writeEOF() {
    send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
  }
}

/// A client whose connection can't end one way only: TLS over Network.framework, where an end
/// sent on the connection never arrives, so neither side would learn the other had finished and
/// the session would stay open for good.
///
/// Ending the write side closes the connection, once what was written has gone out. The other
/// side ending is reported as the connection being gone, not as a half-close to wait out.
final class WholeStream: ByteStream {
  private let connection: NWConnection

  init(_ connection: NWConnection) {
    self.connection = connection
  }

  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, _ isComplete: Bool, Error?) -> Void) {
    connection.receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, _, error in
      if let data, !data.isEmpty {
        // What arrived with the end is handed over first; the next read reports the end.
        completion(data, false, nil)
      } else {
        completion(nil, false, error ?? NWError.posix(.ECONNRESET))
      }
    }
  }

  func write(_ data: Data, completion: @escaping (Error?) -> Void) {
    connection.send(content: data, completion: .contentProcessed { completion($0) })
  }

  func writeEOF() {
    cancel()
  }

  /// Closes behind whatever is still being written, such as the event sent just before the proxy
  /// stops: cancelling outright can drop it.
  func cancel() {
    connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [connection] _ in
      connection.cancel()
    })
  }
}

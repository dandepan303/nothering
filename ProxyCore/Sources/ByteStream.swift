import Foundation
import Network

/// Minimal bidirectional byte stream used by the relay, so the client side can be a raw socket,
/// or something that isn't a connection at all (a stream inside a multiplexed one, handed to
/// `ProxyServer.serve`), while the upstream side stays an `NWConnection`.
///
/// The proxy uses a stream on its own queue, and expects its completions there.
public protocol ByteStream: AnyObject {
  /// Mirrors `NWConnection.receive`: delivers between `minimum` and `maximum` bytes, or fewer at EOF.
  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, _ isComplete: Bool, Error?) -> Void)
  func write(_ data: Data, completion: @escaping (Error?) -> Void)
  /// Half-closes the write side once all pending writes are flushed.
  func writeEOF()
  func cancel()
}

extension NWConnection: ByteStream {
  public func read(minimum: Int, maximum: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
    receive(minimumIncompleteLength: minimum, maximumLength: maximum) { data, _, isComplete, error in
      completion(data, isComplete, error)
    }
  }

  public func write(_ data: Data, completion: @escaping (Error?) -> Void) {
    send(content: data, completion: .contentProcessed { completion($0) })
  }

  public func writeEOF() {
    send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .idempotent)
  }
}

/// A client whose connection can't end one way only: TLS over Network.framework, where an end
/// sent on the connection never arrives, so neither side would learn the other had finished and
/// the session would stay open for good.
///
/// Ending the write side closes the connection, once what was written has gone out. The other
/// side ending is reported as the connection being gone, not as a half-close to wait out.
///
/// Whoever accepted the connection may have read its first bytes, to see what it is. Those are
/// given back here, and are read again before anything else.
final class WholeStream: ByteStream {
  private let connection: NWConnection
  private var alreadyRead: Data

  init(_ connection: NWConnection, alreadyRead: Data = Data()) {
    self.connection = connection
    self.alreadyRead = alreadyRead
  }

  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, _ isComplete: Bool, Error?) -> Void) {
    var head = Data()
    if !alreadyRead.isEmpty {
      head = Data(alreadyRead.prefix(maximum))
      alreadyRead = Data(alreadyRead.dropFirst(head.count))
      guard head.count < minimum else { return completion(head, false, nil) }
    }
    connection.receive(minimumIncompleteLength: minimum - head.count, maximumLength: maximum - head.count) { data, _, _, error in
      if let data, !data.isEmpty {
        // What arrived with the end is handed over first; the next read reports the end.
        completion(head + data, false, nil)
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

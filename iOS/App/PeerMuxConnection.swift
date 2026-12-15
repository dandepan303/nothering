import Foundation
import Network

/// A connection between the Mac and the iPhone that both agreed to multiplex: a `PeerMux` fed
/// from the connection and writing to it. The Mac link tool compiles this same file.
///
/// The connection must be up, and everything here runs on the queue it was started on.
final class PeerMuxConnection {
  let connection: NWConnection
  let mux: PeerMux
  /// Called once, when the connection is gone. Its streams have failed by then.
  var onClose: (() -> Void)?
  /// Called with the size of whatever arrives.
  var onReceive: ((Int) -> Void)?
  private(set) var isClosed = false
  private var isFinishing = false

  init(_ connection: NWConnection, opens: Bool) {
    self.connection = connection
    mux = PeerMux(opens: opens) { [connection] data, completion in
      connection.send(content: data, completion: .contentProcessed { completion($0) })
    }
    mux.onViolation = { [weak self] what in
      PeerTransport.onFailure?("\(connection.endpoint) broke the multiplexing: \(what)")
      self?.close()
    }
  }

  func start() {
    connection.stateUpdateHandler = { [weak self, connection] state in
      switch state {
      case .failed(let error):
        PeerTransport.onFailure?("\(connection.endpoint) failed: \(error)")
        self?.close()
      case .cancelled:
        self?.close()
      default:
        break
      }
    }
    receive()
  }

  private func receive() {
    // Streams hold what arrives up to their windows, so the connection is read as fast as it comes.
    connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
      guard let self, !isClosed else { return }
      if let data, !data.isEmpty {
        onReceive?(data.count)
        mux.receive(data)
      }
      if isComplete || error != nil { close() } else { receive() }
    }
  }

  /// Drops the connection. Every stream on it fails.
  func close() {
    guard !isClosed else { return }
    isClosed = true
    mux.close()
    connection.stateUpdateHandler = nil
    connection.cancel()
    onClose?()
    onClose = nil
  }

  /// Closes behind whatever is still being written, such as the event sent just before the proxy
  /// stops: cancelling outright can drop it.
  func finish() {
    guard !isClosed, !isFinishing else { return }
    isFinishing = true
    connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
      self?.close()
    })
  }
}

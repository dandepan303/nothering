import Foundation
import Network

/// One connection kept open to the iPhone's proxy while the link is in use: its event stream
/// (Nothering's command 0x84), on which the proxy says when it is stopped or the app is closed.
/// That is how the Mac learns at once that the iPhone turned the proxy off, instead of working it
/// out from connections that stop answering.
///
/// Nothing depends on it: when it can't be opened, the link works as before.
final class PhoneWatch {
  enum Event: UInt8 {
    case stopped = 0x01
    case terminating = 0x02
  }

  private let queue: DispatchQueue
  private let connect: () -> NWConnection?
  private let onEvent: (Event) -> Void
  private var connection: NWConnection?
  private var wanted = false
  private var retry: DispatchWorkItem?
  private(set) var isOpen = false

  /// `connect` makes a connection to the iPhone, or nil while it isn't in sight.
  init(queue: DispatchQueue, connect: @escaping () -> NWConnection?, onEvent: @escaping (Event) -> Void) {
    self.queue = queue
    self.connect = connect
    self.onEvent = onEvent
  }

  /// Keeps the stream open while wanted, and lets go of it when not.
  func want(_ wanted: Bool) {
    guard wanted != self.wanted else { return }
    self.wanted = wanted
    if wanted {
      open()
    } else {
      retry?.cancel()
      drop()
    }
  }

  private func open() {
    guard wanted, connection == nil else { return }
    guard let connection = connect() else { return again() }
    self.connection = connection
    connection.stateUpdateHandler = { [weak self, weak connection] state in
      guard let self, let connection, connection === self.connection else { return }
      switch state {
      case .ready: self.ask(connection)
      case .failed, .waiting, .cancelled: self.lost()
      default: break
      }
    }
    connection.start(queue: queue)
    // An iPhone that went out of range leaves the connection preparing forever.
    queue.asyncAfter(deadline: .now() + 10) { [weak self, weak connection] in
      guard let self, let connection, connection === self.connection, !self.isOpen else { return }
      self.lost()
    }
  }

  /// Greeting, then the event stream request (its address is ignored).
  private func ask(_ connection: NWConnection) {
    exchange(connection, [0x05, 0x01, 0x00], replyLength: 2) { [weak self] reply in
      guard reply == [0x05, 0x00] else { self?.lost(); return }
      self?.exchange(connection, [0x05, 0x84, 0x00, 0x01, 0, 0, 0, 0, 0, 0], replyLength: 10) { [weak self] reply in
        guard let self, reply[1] == 0x00 else { self?.lost(); return }
        self.isOpen = true
        self.listen(connection)
      }
    }
  }

  private func listen(_ connection: NWConnection) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 16) { [weak self] data, _, isComplete, error in
      guard let self, connection === self.connection else { return }
      for byte in data ?? Data() {
        if let event = Event(rawValue: byte) { self.onEvent(event) }
      }
      if isComplete || error != nil { self.lost() } else { self.listen(connection) }
    }
  }

  private func exchange(_ connection: NWConnection, _ bytes: [UInt8], replyLength: Int, then next: @escaping ([UInt8]) -> Void) {
    connection.send(content: Data(bytes), completion: .contentProcessed { [weak self] error in
      guard let self, connection === self.connection else { return }
      guard error == nil else { return self.lost() }
      connection.receive(minimumIncompleteLength: replyLength, maximumLength: replyLength) { [weak self] data, _, _, _ in
        guard let self, connection === self.connection else { return }
        guard let data, data.count == replyLength else { return self.lost() }
        next([UInt8](data))
      }
    })
  }

  private func lost() {
    drop()
    again()
  }

  private func drop() {
    let connection = self.connection
    self.connection = nil
    isOpen = false
    connection?.cancel()
  }

  private func again() {
    retry?.cancel()
    let retry = DispatchWorkItem { [weak self] in self?.open() }
    self.retry = retry
    queue.asyncAfter(deadline: .now() + 3, execute: retry)
  }
}

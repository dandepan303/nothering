import Foundation
import Network

/// The iPhone's event stream (Nothering's command 0x84), kept open while the link is in use: on
/// it the proxy says when it is stopped or the app is closed. That is how the Mac learns at once
/// that the iPhone turned the proxy off, instead of working it out from sessions that stop
/// being answered.
///
/// It is a session like any other: a stream inside a shared connection, or a connection of its
/// own when the iPhone doesn't multiplex. Nothing depends on it: when it can't be opened, the
/// link works as before.
final class PhoneWatch {
  enum Event: UInt8 {
    case stopped = 0x01
    case terminating = 0x02
  }

  private let queue: DispatchQueue
  private let open: (@escaping (PhoneLinks.Way?) -> Void) -> PhoneLinks.Request
  private let onEvent: (Event) -> Void
  private var request: PhoneLinks.Request?
  private var side: ByteStream?
  private var wanted = false
  private var retry: DispatchWorkItem?
  private(set) var isOpen = false

  /// `open` asks for a way to the iPhone (`PhoneLinks.open`).
  init(queue: DispatchQueue, open: @escaping (@escaping (PhoneLinks.Way?) -> Void) -> PhoneLinks.Request, onEvent: @escaping (Event) -> Void) {
    self.queue = queue
    self.open = open
    self.onEvent = onEvent
  }

  /// Keeps the stream open while wanted, and lets go of it when not.
  func want(_ wanted: Bool) {
    guard wanted != self.wanted else { return }
    self.wanted = wanted
    if wanted {
      ask()
    } else {
      retry?.cancel()
      drop()
    }
  }

  /// Opens the stream again at once, on whatever connection the link gives it now: after the
  /// link has moved to another path, or dropped the connections it had.
  func reopen() {
    guard wanted else { return }
    retry?.cancel()
    drop()
    ask()
  }

  private func ask() {
    guard wanted, side == nil, request == nil else { return }
    // The answer can come before `open` returns, when a shared connection is there already.
    var answered = false
    let request = open { [weak self] way in
      answered = true
      guard let self, wanted, side == nil else {
        way?.side.cancel()
        return
      }
      self.request = nil
      guard let way else { return again() }
      let side = way.side
      self.side = side
      if way.isStream {
        // A stream is new to the iPhone's proxy: greeting first, then the request.
        exchange(side, [0x05, 0x01, 0x00], replyLength: 2) { [weak self] reply in
          guard reply == [0x05, 0x00] else { self?.lost(); return }
          self?.request(on: side)
        }
      } else {
        request(on: side)
      }
      // An iPhone that went out of range never answers.
      queue.asyncAfter(deadline: .now() + 10) { [weak self] in
        guard let self, side === self.side, !isOpen else { return }
        lost()
      }
    }
    if !answered { self.request = request }
  }

  /// The event stream request (its address is ignored).
  private func request(on side: ByteStream) {
    exchange(side, [0x05, 0x84, 0x00, 0x01, 0, 0, 0, 0, 0, 0], replyLength: 10) { [weak self] reply in
      guard let self, reply[1] == 0x00 else { self?.lost(); return }
      isOpen = true
      listen(side)
    }
  }

  private func listen(_ side: ByteStream) {
    side.read(minimum: 1, maximum: 16) { [weak self] data, isComplete, error in
      guard let self, side === self.side else { return }
      for byte in data ?? Data() {
        if let event = Event(rawValue: byte) { onEvent(event) }
      }
      if isComplete || error != nil { lost() } else { listen(side) }
    }
  }

  private func exchange(_ side: ByteStream, _ bytes: [UInt8], replyLength: Int, then next: @escaping ([UInt8]) -> Void) {
    side.write(Data(bytes)) { [weak self] error in
      guard let self, side === self.side else { return }
      guard error == nil else { return lost() }
      side.read(minimum: replyLength, maximum: replyLength) { [weak self] data, _, _ in
        guard let self, side === self.side else { return }
        guard let data, data.count == replyLength else { return lost() }
        next([UInt8](data))
      }
    }
  }

  private func lost() {
    drop()
    again()
  }

  private func drop() {
    request?.cancel()
    request = nil
    let side = self.side
    self.side = nil
    isOpen = false
    side?.cancel()
  }

  private func again() {
    retry?.cancel()
    let retry = DispatchWorkItem { [weak self] in self?.ask() }
    self.retry = retry
    queue.asyncAfter(deadline: .now() + 3, execute: retry)
  }
}

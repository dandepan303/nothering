import Foundation

/// Many streams inside one connection between the Mac and the iPhone, so a proxied connection
/// costs neither a lookup nor a handshake of its own. The Mac link tool compiles this same file.
///
/// A frame is a kind (1 byte), a stream ID (UInt32, big-endian), a length (UInt16, big-endian) and
/// that many bytes of payload:
///
///   open    the Mac starts a stream; it chooses the IDs, which only go up
///   data    bytes of the stream, counted against the receiver's window
///   end     this side has finished sending; the other direction goes on
///   reset   the stream is gone both ways (what was sent before it can still be read)
///   window  the reader took this many bytes (UInt32) out of its buffer: as many more may be sent
///
/// Every stream starts with `initialWindow` bytes of credit each way. A writer that has used its
/// credit waits for more, so a stream nobody reads holds at most a window's worth of memory and
/// never holds up the others. A frame of a kind this doesn't know is skipped, so kinds can be
/// added; one that breaks the rules above ends the connection.
///
/// Nothing here knows about a network or a queue: bytes from the connection are handed to
/// `receive`, and bytes for it come out of the closure given at the start. All of it, streams
/// included, must be used from one queue.
final class PeerMux {
  enum Kind: UInt8 {
    case open = 1
    case data = 2
    case end = 3
    case reset = 4
    case window = 5
  }

  enum Failure: Error, Equatable {
    /// The other side let go of the stream.
    case reset
    /// The connection the stream was in is gone.
    case connectionClosed
    /// The other side broke the protocol, which ended the connection.
    case violation(String)
    /// The stream was cancelled, or its sending side ended, on this side.
    case closed
  }

  static let headerLength = 7
  /// How much a stream's reader lets the other side send ahead of it.
  static let initialWindow = 256 * 1024
  /// The most a data frame sent from here carries, so that streams take turns on the connection.
  /// A frame from the other side may carry up to 65535.
  static let maxDataLength = 16 * 1024
  /// Credit is given back once this much has been read, not after every read.
  static let windowUpdateThreshold = initialWindow / 4

  /// Whether this side opens the streams (the Mac) or is handed them (the iPhone).
  let opens: Bool
  /// Called with each stream the other side opens.
  var onStream: ((PeerMuxStream) -> Void)?
  /// Called when the other side breaks the protocol. The streams have been failed by then; the
  /// connection is the caller's to close.
  var onViolation: ((String) -> Void)?
  /// Called whenever the last open stream is gone.
  var onEmpty: (() -> Void)?

  private let output: (Data, @escaping (Error?) -> Void) -> Void
  private var streams: [UInt32: PeerMuxStream] = [:]
  private var lastID: UInt32 = 0
  private var input = Data()
  private var isReceiving = false
  private(set) var isClosed = false

  /// Streams that haven't ended both ways yet.
  var streamCount: Int { streams.count }

  /// `output` takes bytes for the connection, in order, and reports when they have gone out.
  init(opens: Bool, output: @escaping (Data, @escaping (Error?) -> Void) -> Void) {
    self.opens = opens
    self.output = output
  }

  /// Starts a stream. Nil once the connection is closed or has run out of IDs, and on the side
  /// that doesn't open streams.
  func open() -> PeerMuxStream? {
    guard opens, !isClosed, lastID < UInt32.max else { return nil }
    lastID += 1
    let stream = PeerMuxStream(id: lastID, mux: self)
    streams[lastID] = stream
    send(Self.frame(.open, stream: lastID))
    return stream
  }

  /// Takes bytes as they arrive on the connection, in whatever pieces.
  func receive(_ bytes: Data) {
    guard !isClosed, !bytes.isEmpty else { return }
    if input.isEmpty { input = bytes } else { input.append(bytes) }
    // A stream's reader can cause more to arrive while a frame is being handled (in tests, where
    // both ends are in one process). That is appended, and the loop below gets to it.
    guard !isReceiving else { return }
    isReceiving = true
    defer { isReceiving = false }

    var offset = 0
    while !isClosed, input.count - offset >= Self.headerLength {
      let start = input.startIndex + offset
      let kind = input[start]
      let id = UInt32(input[start + 1]) << 24 | UInt32(input[start + 2]) << 16 | UInt32(input[start + 3]) << 8 | UInt32(input[start + 4])
      let length = Int(input[start + 5]) << 8 | Int(input[start + 6])
      guard input.count - offset >= Self.headerLength + length else { break }
      let payload = input.subdata(in: (start + Self.headerLength)..<(start + Self.headerLength + length))
      offset += Self.headerLength + length
      handle(kind: kind, stream: id, payload: payload)
    }
    guard !isClosed else { return }
    // What is left is the start of a frame whose rest hasn't arrived.
    input = offset == input.count ? Data() : input.subdata(in: (input.startIndex + offset)..<input.endIndex)
  }

  /// The connection is gone: every stream fails, and nothing more is sent or taken.
  func close(_ failure: Failure = .connectionClosed) {
    guard !isClosed else { return }
    isClosed = true
    input = Data()
    let open = streams.values.sorted { $0.id < $1.id }
    streams.removeAll()
    for stream in open {
      stream.fail(failure)
    }
  }

  private func handle(kind: UInt8, stream id: UInt32, payload: Data) {
    switch Kind(rawValue: kind) {
    case .open:
      guard !opens else { return violation("the side that doesn't open streams opened one") }
      // Also refuses stream 0, and an ID that is or was in use.
      guard id > lastID else { return violation("stream \(id) opened after stream \(lastID)") }
      lastID = id
      let stream = PeerMuxStream(id: id, mux: self)
      streams[id] = stream
      if let onStream { onStream(stream) } else { stream.cancel() }
    case .data:
      // A stream that isn't there was reset or cancelled here while this was on its way.
      streams[id]?.received(payload)
    case .end:
      streams[id]?.receivedEnd()
    case .reset:
      streams[id]?.receivedReset()
    case .window:
      guard payload.count == 4 else { return violation("a window frame of \(payload.count) bytes") }
      let start = payload.startIndex
      let credit = UInt32(payload[start]) << 24 | UInt32(payload[start + 1]) << 16 | UInt32(payload[start + 2]) << 8 | UInt32(payload[start + 3])
      streams[id]?.receivedCredit(Int(credit))
    case nil:
      // A kind from a later version: its length says where the next frame starts.
      break
    }
  }

  func violation(_ what: String) {
    guard !isClosed else { return }
    close(.violation(what))
    onViolation?(what)
  }

  // MARK: For the streams

  func send(_ frames: Data, completion: ((Error?) -> Void)? = nil) {
    guard !isClosed else {
      completion?(Failure.connectionClosed)
      return
    }
    output(frames, completion ?? { _ in })
  }

  /// A stream that has ended both ways, or was reset, takes no more frames.
  func forget(_ stream: PeerMuxStream) {
    guard streams[stream.id] === stream else { return }
    streams[stream.id] = nil
    if streams.isEmpty { onEmpty?() }
  }

  func isOpen(_ stream: PeerMuxStream) -> Bool {
    streams[stream.id] === stream
  }

  // MARK: Frames

  static func frame(_ kind: Kind, stream id: UInt32, payload: Data = Data()) -> Data {
    var frame = Data(capacity: headerLength + payload.count)
    appendHeader(to: &frame, kind: kind, stream: id, length: payload.count)
    frame.append(payload)
    return frame
  }

  static func windowFrame(stream id: UInt32, credit: Int) -> Data {
    let credit = UInt32(clamping: credit)
    return frame(.window, stream: id, payload: Data([UInt8(credit >> 24), UInt8(credit >> 16 & 0xFF), UInt8(credit >> 8 & 0xFF), UInt8(credit & 0xFF)]))
  }

  /// `count` bytes of `data` from `offset`, as one data frame after another.
  static func dataFrames(stream id: UInt32, _ data: Data, from offset: Int, count: Int) -> Data {
    var frames = Data(capacity: count + headerLength * (count / maxDataLength + 1))
    var position = data.startIndex + offset
    let end = position + count
    while position < end {
      let length = min(maxDataLength, end - position)
      appendHeader(to: &frames, kind: .data, stream: id, length: length)
      frames.append(data[position..<(position + length)])
      position += length
    }
    return frames
  }

  private static func appendHeader(to frame: inout Data, kind: Kind, stream id: UInt32, length: Int) {
    frame.append(contentsOf: [
      kind.rawValue,
      UInt8(id >> 24), UInt8(id >> 16 & 0xFF), UInt8(id >> 8 & 0xFF), UInt8(id & 0xFF),
      UInt8(length >> 8), UInt8(length & 0xFF),
    ])
  }
}

/// One stream of a `PeerMux`. It reads and writes as a connection does (the proxy's `ByteStream`),
/// and unlike the TLS connection it is carried in, it ends one way: after `writeEOF` the other
/// side can still answer.
final class PeerMuxStream {
  let id: UInt32
  private weak var mux: PeerMux?

  // Receiving
  private var buffer = Data()
  /// How much of `buffer` the reader has taken already: taking from the front of a large buffer
  /// in small pieces would otherwise move the rest every time.
  private var taken = 0
  private var pendingRead: (minimum: Int, maximum: Int, completion: (Data?, Bool, Error?) -> Void)?
  private var isFulfillingRead = false
  private var remoteEnded = false
  /// How many more bytes the other side may send before it has to wait for credit.
  private var allowance = PeerMux.initialWindow
  /// Bytes the reader took that the other side hasn't been given credit for yet.
  private var unacknowledged = 0

  // Sending
  private var credit = PeerMux.initialWindow
  private var pendingWrites: [(data: Data, offset: Int, completion: (Error?) -> Void)] = []
  private var wantsEnd = false
  private var localEnded = false

  private var failure: PeerMux.Failure?
  private var isCancelled = false

  /// Bytes received that the reader hasn't taken yet. Never more than the window.
  var buffered: Int { buffer.count - taken }

  init(id: UInt32, mux: PeerMux) {
    self.id = id
    self.mux = mux
  }

  /// Mirrors `NWConnection.receive`: delivers between `minimum` and `maximum` bytes, or fewer at the end.
  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, _ isComplete: Bool, Error?) -> Void) {
    guard !isCancelled else { return completion(nil, false, PeerMux.Failure.closed) }
    pendingRead = (minimum, maximum, completion)
    fulfillRead()
  }

  func write(_ data: Data, completion: @escaping (Error?) -> Void) {
    if let failure { return completion(failure) }
    guard !isCancelled, !wantsEnd else { return completion(PeerMux.Failure.closed) }
    guard !data.isEmpty else { return completion(nil) }
    pendingWrites.append((data, 0, completion))
    flushWrites()
  }

  /// Ends the sending side once everything written has gone out. The other side can still send.
  func writeEOF() {
    guard !wantsEnd else { return }
    wantsEnd = true
    flushWrites()
  }

  /// Lets go of the stream. Unless it had ended both ways already, the other side is told it is gone.
  func cancel() {
    guard !isCancelled else { return }
    isCancelled = true
    pendingRead = nil
    pendingWrites.removeAll()
    buffer = Data()
    taken = 0
    guard let mux, mux.isOpen(self) else { return }
    mux.send(PeerMux.frame(.reset, stream: id))
    mux.forget(self)
  }

  // MARK: From the multiplexer

  func received(_ payload: Data) {
    guard !remoteEnded else {
      mux?.violation("data on stream \(id) after its end")
      return
    }
    guard payload.count <= allowance else {
      mux?.violation("stream \(id) sent \(payload.count) bytes with \(allowance) of its window left")
      return
    }
    allowance -= payload.count
    if buffer.isEmpty { buffer = payload } else { buffer.append(payload) }
    fulfillRead()
  }

  func receivedEnd() {
    guard !remoteEnded else { return }
    remoteEnded = true
    if localEnded { mux?.forget(self) }
    fulfillRead()
  }

  func receivedReset() {
    mux?.forget(self)
    fail(.reset)
  }

  func receivedCredit(_ more: Int) {
    // More than a UInt32 of credit outstanding is no flow control any more.
    guard credit + more <= Int(UInt32.max) else {
      mux?.violation("stream \(id) was given more credit than a window frame can carry")
      return
    }
    credit += more
    flushWrites()
  }

  /// The stream can't go on. What was written and not sent is lost, and the writers are told.
  /// What had arrived can still be read, and then the reader is told too: a far server's last
  /// bytes often come just ahead of the reset that says it is gone.
  func fail(_ failure: PeerMux.Failure) {
    guard self.failure == nil, !isCancelled else { return }
    self.failure = failure
    let writes = pendingWrites
    pendingWrites.removeAll()
    for write in writes {
      write.completion(failure)
    }
    fulfillRead()
  }

  // MARK: Reading

  private func fulfillRead() {
    // A reader that asks again from inside its completion is served by this loop, not by
    // recursion: a long run of small reads over a full buffer would overflow the stack.
    guard !isFulfillingRead else { return }
    isFulfillingRead = true
    defer { isFulfillingRead = false }
    while let request = pendingRead {
      if buffered == 0, !remoteEnded, let failure {
        pendingRead = nil
        request.completion(nil, false, failure)
        continue
      }
      // At the end, or once the stream has failed, a read gets what is left, short of its minimum.
      guard buffered >= max(request.minimum, 1) || remoteEnded || failure != nil else { return }
      let count = min(request.maximum, buffered)
      let chunk: Data
      if count == 0 {
        chunk = Data()
      } else if taken == 0, count == buffer.count {
        // Hands the whole buffer over instead of copying it out.
        chunk = buffer
        buffer = Data()
      } else {
        chunk = buffer.subdata(in: (buffer.startIndex + taken)..<(buffer.startIndex + taken + count))
        taken += count
        if taken == buffer.count {
          buffer = Data()
          taken = 0
        } else if taken >= 64 * 1024 {
          buffer = buffer.subdata(in: (buffer.startIndex + taken)..<buffer.endIndex)
          taken = 0
        }
      }
      pendingRead = nil
      giveBack(count)
      request.completion(chunk.isEmpty ? nil : chunk, remoteEnded && buffered == 0, nil)
    }
  }

  /// Lets the other side send as much again as the reader just took.
  private func giveBack(_ count: Int) {
    unacknowledged += count
    // Nothing more comes once the other side has ended, so there is nothing to make room for.
    guard unacknowledged >= PeerMux.windowUpdateThreshold, !remoteEnded, failure == nil, let mux, mux.isOpen(self) else { return }
    allowance += unacknowledged
    mux.send(PeerMux.windowFrame(stream: id, credit: unacknowledged))
    unacknowledged = 0
  }

  // MARK: Writing

  private func flushWrites() {
    guard failure == nil, !isCancelled, let mux else { return }
    while credit > 0, let write = pendingWrites.first {
      let count = min(write.data.count - write.offset, credit)
      let frames = PeerMux.dataFrames(stream: id, write.data, from: write.offset, count: count)
      credit -= count
      // The queue is put right before anything goes out: the completion may write again.
      if write.offset + count == write.data.count {
        pendingWrites.removeFirst()
        mux.send(frames, completion: write.completion)
      } else {
        pendingWrites[0].offset += count
        mux.send(frames)
      }
      guard failure == nil, !isCancelled else { return }
    }
    if wantsEnd, !localEnded, pendingWrites.isEmpty {
      localEnded = true
      mux.send(PeerMux.frame(.end, stream: id))
      if remoteEnded { mux.forget(self) }
    }
  }
}

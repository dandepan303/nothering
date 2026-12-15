import Foundation

// Checks for PeerMux, run by Tests/run.sh: two multiplexers wired back to back in memory, with
// no network and no queue, so every interleaving here is the same on every run.

var failures = 0
var checks = 0
func check(_ condition: Bool, _ what: String) {
  checks += 1
  if !condition {
    failures += 1
    print("FAILED: \(what)")
  }
}

/// Bytes that are the same on every run and different for every seed.
func noise(_ count: Int, seed: UInt64) -> Data {
  var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
  var data = Data(count: count)
  data.withUnsafeMutableBytes { bytes in
    for index in 0..<count {
      state ^= state << 13
      state ^= state >> 7
      state ^= state << 17
      bytes[index] = UInt8(truncatingIfNeeded: state >> 24)
    }
  }
  return data
}

struct Dice {
  var state: UInt64
  mutating func roll(_ below: Int) -> Int {
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return Int(state % UInt64(below))
  }
}

/// The Mac's multiplexer and the iPhone's, and what each has written for the other. Nothing
/// crosses until `run` carries it, so a check decides when, and in what pieces.
final class Pair {
  private(set) var mac: PeerMux!
  private(set) var phone: PeerMux!
  var toPhone: [(Data, (Error?) -> Void)] = []
  var toMac: [(Data, (Error?) -> Void)] = []
  /// Streams the iPhone's side was handed, in order.
  var accepted: [PeerMuxStream] = []
  var onAccept: ((PeerMuxStream) -> Void)?
  var violations: [String] = []
  /// When set, bytes arrive in pieces of at most this size.
  var pieces: (() -> Int)?
  var carriedToPhone = 0
  var carriedToMac = 0

  init() {
    mac = PeerMux(opens: true) { [unowned self] data, done in toPhone.append((data, done)) }
    phone = PeerMux(opens: false) { [unowned self] data, done in toMac.append((data, done)) }
    phone.onStream = { [unowned self] stream in
      accepted.append(stream)
      onAccept?(stream)
    }
    mac.onViolation = { [unowned self] in violations.append("mac: \($0)") }
    phone.onViolation = { [unowned self] in violations.append("phone: \($0)") }
  }

  /// Bytes written and not yet carried across.
  var waitingForPhone: Int { toPhone.reduce(0) { $0 + $1.0.count } }

  /// Carries what each side wrote to the other, in turns, until neither has anything left to say.
  func run() {
    while !toPhone.isEmpty || !toMac.isEmpty {
      if !toPhone.isEmpty {
        let (data, done) = toPhone.removeFirst()
        carriedToPhone += data.count
        done(nil)
        deliver(data, to: phone)
      }
      if !toMac.isEmpty {
        let (data, done) = toMac.removeFirst()
        carriedToMac += data.count
        done(nil)
        deliver(data, to: mac)
      }
    }
  }

  private func deliver(_ data: Data, to mux: PeerMux) {
    guard let pieces else { return mux.receive(data) }
    var offset = 0
    while offset < data.count {
      let count = min(max(pieces(), 1), data.count - offset)
      mux.receive(data.subdata(in: offset..<(offset + count)))
      offset += count
    }
  }
}

/// Reads a stream to its end, as a relay's pump does.
final class Reader {
  let stream: PeerMuxStream
  var data = Data()
  var ended = false
  var error: Error?
  var mostBuffered = 0
  private let chunk: Int
  var onEnd: (() -> Void)?

  init(_ stream: PeerMuxStream, chunk: Int = 64 * 1024, start: Bool = true) {
    self.stream = stream
    self.chunk = chunk
    if start { read() }
  }

  func read() {
    mostBuffered = max(mostBuffered, stream.buffered)
    stream.read(minimum: 1, maximum: chunk) { [self] data, isComplete, error in
      if let data { self.data.append(data) }
      if let error {
        self.error = error
      } else if isComplete {
        ended = true
        onEnd?()
      } else {
        read()
      }
    }
  }
}

/// Writes and remembers whether the write has completed.
final class Written {
  var done = false
  var error: Error?

  init(_ stream: PeerMuxStream, _ data: Data) {
    stream.write(data) { [self] error in
      done = true
      self.error = error
    }
  }
}

func frame(_ kind: UInt8, _ stream: UInt32, _ payload: [UInt8] = []) -> Data {
  Data([kind, UInt8(stream >> 24), UInt8(stream >> 16 & 0xFF), UInt8(stream >> 8 & 0xFF), UInt8(stream & 0xFF), UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)] + payload)
}

// MARK: - The checks

func framesAreAsDocumented() {
  check(PeerMux.frame(.open, stream: 1) == Data([1, 0, 0, 0, 1, 0, 0]), "an open frame is kind 1, the ID, and no payload")
  check(PeerMux.frame(.data, stream: 0x0102_0304, payload: Data([9, 8])) == Data([2, 1, 2, 3, 4, 0, 2, 9, 8]), "a data frame carries its ID and length big-endian")
  check(PeerMux.frame(.end, stream: 7) == Data([3, 0, 0, 0, 7, 0, 0]), "an end frame is kind 3")
  check(PeerMux.frame(.reset, stream: 7) == Data([4, 0, 0, 0, 7, 0, 0]), "a reset frame is kind 4")
  check(PeerMux.windowFrame(stream: 7, credit: 65536) == Data([5, 0, 0, 0, 7, 0, 4, 0, 1, 0, 0]), "a window frame carries its credit as a UInt32")
  let large = noise(40000, seed: 1)
  let frames = PeerMux.dataFrames(stream: 3, large, from: 0, count: large.count)
  check(frames.count == large.count + 3 * PeerMux.headerLength, "40000 bytes go out as three data frames")
  check(frames.prefix(7) == Data([2, 0, 0, 0, 3, 0x40, 0x00]), "the first of them is as large as a data frame gets")
}

func aStreamCarriesBytesBothWays() {
  let pair = Pair()
  var phoneReader: Reader?
  pair.onAccept = { phoneReader = Reader($0) }
  let stream = pair.mac.open()!
  let macReader = Reader(stream)
  let hello = Written(stream, Data("hello".utf8))
  pair.run()
  check(pair.accepted.count == 1 && pair.accepted[0].id == 1, "the iPhone is handed the stream the Mac opened, with its ID")
  check(hello.done && hello.error == nil, "a write completes once it has gone out")
  check(phoneReader?.data == Data("hello".utf8), "what the Mac wrote arrives")
  _ = Written(pair.accepted[0], Data("world".utf8))
  pair.run()
  check(macReader.data == Data("world".utf8), "what the iPhone wrote arrives")
  check(!macReader.ended && phoneReader?.ended == false, "neither side has seen an end")
  check(pair.mac.streamCount == 1 && pair.phone.streamCount == 1, "the stream is open on both sides")
  check(pair.phone.open() == nil, "the iPhone's side doesn't open streams")
}

func manyStreamsAtOnce() {
  let pair = Pair()
  var dice = Dice(state: 42)
  pair.pieces = { 1 + dice.roll(5000) }
  let count = 300
  var sizes = Dice(state: 7)
  var phoneReaders: [UInt32: Reader] = [:]
  // The iPhone's side answers each stream, once the Mac has finished it, with bytes of its own.
  pair.onAccept = { stream in
    let reader = Reader(stream, chunk: 1 + Int(stream.id) * 37 % 9000)
    phoneReaders[stream.id] = reader
    reader.onEnd = {
      stream.write(noise(Int(stream.id) * 613 % 150_000, seed: UInt64(stream.id) + 1_000_000)) { _ in }
      stream.writeEOF()
    }
  }
  var streams: [PeerMuxStream] = []
  var macReaders: [Reader] = []
  var sent: [Data] = []
  for index in 0..<count {
    let stream = pair.mac.open()!
    streams.append(stream)
    macReaders.append(Reader(stream, chunk: 1 + index * 91 % 70000))
    sent.append(noise(sizes.roll(200_000), seed: UInt64(index)))
  }
  // Written in two halves, in an order that mixes the streams, with a turn of the wire in between.
  for index in 0..<count {
    _ = Written(streams[index], sent[index].prefix(sent[index].count / 2))
  }
  pair.run()
  for index in (0..<count).reversed() {
    _ = Written(streams[index], sent[index].suffix(from: sent[index].count / 2))
    streams[index].writeEOF()
  }
  pair.run()

  var wrong = 0
  for index in 0..<count {
    let id = UInt32(index + 1)
    if phoneReaders[id]?.data != sent[index] || phoneReaders[id]?.ended != true { wrong += 1 }
    if macReaders[index].data != noise(Int(id) * 613 % 150_000, seed: UInt64(id) + 1_000_000) || !macReaders[index].ended { wrong += 1 }
  }
  check(wrong == 0, "\(count) streams at once each carry their own bytes both ways, whole and in order (\(wrong) wrong)")
  let most = (phoneReaders.values.map(\.mostBuffered) + macReaders.map(\.mostBuffered)).max() ?? 0
  check(most <= PeerMux.initialWindow, "no stream ever held more than its window (\(most))")
  check(pair.mac.streamCount == 0 && pair.phone.streamCount == 0, "a stream that ended both ways is gone from both sides")
  check(pair.violations.isEmpty, "nothing broke the protocol (\(pair.violations))")
}

func endsGoOneWay() {
  // The Mac finishes sending, and only then does the iPhone answer.
  let pair = Pair()
  let stream = pair.mac.open()!
  let macReader = Reader(stream)
  _ = Written(stream, Data("question".utf8))
  stream.writeEOF()
  pair.run()
  let phoneStream = pair.accepted[0]
  let phoneReader = Reader(phoneStream)
  check(phoneReader.data == Data("question".utf8) && phoneReader.ended, "the iPhone reads what the Mac sent, and its end")
  check(!macReader.ended && pair.mac.streamCount == 1, "the Mac's stream is still open for the answer")
  let late = Written(stream, Data("more".utf8))
  check(late.done && late.error != nil, "writing after the end is refused")
  _ = Written(phoneStream, Data("answer".utf8))
  pair.run()
  check(macReader.data == Data("answer".utf8) && !macReader.ended, "a side that ended first still gets its answer")
  phoneStream.writeEOF()
  pair.run()
  check(macReader.ended, "and then the end")
  check(pair.mac.streamCount == 0 && pair.phone.streamCount == 0, "ended both ways, the stream is gone")
  let before = pair.carriedToPhone + pair.carriedToMac
  stream.cancel()
  phoneStream.cancel()
  pair.run()
  check(pair.carriedToPhone + pair.carriedToMac == before, "letting go of a stream that ended both ways sends nothing")

  // The other way round: the iPhone finishes first, and the Mac goes on sending.
  let other = Pair()
  let second = other.mac.open()!
  let secondReader = Reader(second)
  other.run()
  other.accepted[0].writeEOF()
  let listening = Reader(other.accepted[0])
  other.run()
  check(secondReader.ended && secondReader.data.isEmpty, "an end with nothing before it is an end")
  let after = Written(second, noise(300_000, seed: 3))
  other.run()
  check(after.done && listening.data == noise(300_000, seed: 3), "the Mac can still send more than a window after the iPhone's end")
  second.writeEOF()
  other.run()
  check(listening.ended && other.mac.streamCount == 0 && other.phone.streamCount == 0, "and its own end closes the stream")

  // An end waits for what was written before it.
  let third = Pair()
  let slow = third.mac.open()!
  let queued = Written(slow, noise(400_000, seed: 4))
  slow.writeEOF()
  third.run()
  check(!queued.done, "a write larger than the window is still waiting")
  let drain = Reader(third.accepted[0])
  third.run()
  check(queued.done && drain.data == noise(400_000, seed: 4) && drain.ended, "the end arrives after everything written before it")
}

func resetsEndBothWays() {
  // The Mac lets go while the iPhone is reading.
  let pair = Pair()
  let stream = pair.mac.open()!
  pair.run()
  let phoneReader = Reader(pair.accepted[0])
  stream.cancel()
  check(pair.mac.streamCount == 0, "a cancelled stream is gone at once on its own side")
  pair.run()
  check(phoneReader.error as? PeerMux.Failure == .reset, "a read waiting on the other side fails with the reset")
  let late = Written(pair.accepted[0], Data("late".utf8))
  check(late.error as? PeerMux.Failure == .reset, "and so does a write after it")
  check(pair.phone.streamCount == 0, "the reset stream is gone from the iPhone's side too")

  // The iPhone lets go while the Mac waits for credit, with data still on its way.
  let other = Pair()
  let second = other.mac.open()!
  let macReader = Reader(second)
  let blocked = Written(second, noise(600_000, seed: 5))
  check(!blocked.done, "a write past the window waits")
  other.run() // the first window's worth goes out…
  other.accepted[0].cancel() // …and the iPhone lets go without reading any of it
  other.run()
  check(blocked.done && blocked.error as? PeerMux.Failure == .reset, "a write waiting for credit fails with the reset")
  check(macReader.error as? PeerMux.Failure == .reset, "and the read with it")
  check(other.mac.streamCount == 0 && other.phone.streamCount == 0, "gone from both sides")

  // Frames for a stream that was reset here, already on their way, are dropped.
  let third = Pair()
  let doomed = third.mac.open()!
  let kept = third.mac.open()!
  third.run()
  _ = Written(third.accepted[0], noise(1000, seed: 6))
  third.accepted[0].writeEOF()
  _ = Written(third.accepted[1], Data("kept".utf8))
  doomed.cancel()
  let keptReader = Reader(kept)
  third.run()
  check(third.violations.isEmpty, "data and an end for a stream reset meanwhile are not a fault")
  check(keptReader.data == Data("kept".utf8), "and the stream beside it is untouched")

  // What was sent before a reset is still read: a far server's last bytes come just ahead of it.
  let fourth = Pair()
  let asking = fourth.mac.open()!
  fourth.run()
  _ = Written(fourth.accepted[0], Data("the answer".utf8))
  fourth.accepted[0].cancel()
  fourth.run()
  let unread = Written(asking, Data("too late".utf8))
  check(unread.error as? PeerMux.Failure == .reset, "after a reset, writing fails at once")
  let lateReader = Reader(asking, chunk: 4)
  check(lateReader.data == Data("the answer".utf8) && lateReader.error as? PeerMux.Failure == .reset, "what arrived ahead of a reset is read first, and then the reset")

  // Cancelling again, or after a reset, says nothing more.
  let quiet = third.carriedToPhone
  doomed.cancel()
  third.accepted[0].cancel()
  third.run()
  check(third.carriedToPhone == quiet, "a second cancel sends nothing")
}

func aSlowReaderHoldsOnlyItsWindow() {
  let pair = Pair()
  let stalled = pair.mac.open()!
  let flowing = pair.mac.open()!
  let megabyte = noise(1_000_000, seed: 8)
  let first = Written(stalled, megabyte)
  check(pair.waitingForPhone <= PeerMux.initialWindow + 2 * PeerMux.headerLength * (PeerMux.initialWindow / PeerMux.maxDataLength + 2),
        "only a window's worth of a large write is put on the wire (\(pair.waitingForPhone))")
  pair.run()
  check(!first.done, "the writer waits while nobody reads")
  check(pair.accepted[0].buffered == PeerMux.initialWindow, "the unread stream holds exactly its window (\(pair.accepted[0].buffered))")

  // The stream beside it isn't held up.
  let flowingReader = Reader(pair.accepted[1])
  let second = Written(flowing, megabyte)
  pair.run()
  check(second.done && flowingReader.data == megabyte, "another stream carries a megabyte meanwhile")
  check(!first.done && pair.accepted[0].buffered == PeerMux.initialWindow, "and the stalled one is as it was")

  // Still nothing more queued anywhere for the stalled stream, however long it waits.
  for _ in 0..<5 { pair.run() }
  check(pair.toPhone.isEmpty && pair.toMac.isEmpty, "a writer without credit puts nothing more on the wire")

  let stalledReader = Reader(pair.accepted[0], chunk: 1000)
  pair.run()
  check(first.done && first.error == nil && stalledReader.data == megabyte, "once it is read, all of it arrives, in order")
  check(stalledReader.mostBuffered <= PeerMux.initialWindow, "and it never held more than its window (\(stalledReader.mostBuffered))")

  // Many writes queued behind one another keep their order.
  let orderly = pair.mac.open()!
  var expected = Data()
  var completed: [Int] = []
  for index in 0..<40 {
    let part = noise(20_000 + index, seed: UInt64(100 + index))
    expected.append(part)
    orderly.write(part) { _ in completed.append(index) }
  }
  orderly.writeEOF()
  pair.run()
  let orderlyReader = Reader(pair.accepted[2], chunk: 777)
  pair.run()
  check(orderlyReader.data == expected && orderlyReader.ended, "writes queued past the window arrive in the order they were made")
  check(completed == Array(0..<40), "and complete in that order")
  check(pair.violations.isEmpty, "nothing broke the protocol (\(pair.violations))")
}

/// What a fresh side made of a run of bytes: every stream's bytes, end and error.
func outcome(of bytes: Data, opens: Bool, pieces: [Int]) -> String {
  var violations: [String] = []
  var readers: [Reader] = []
  let mux = PeerMux(opens: opens) { _, done in done(nil) }
  mux.onViolation = { violations.append($0) }
  if opens {
    for _ in 0..<3 { readers.append(Reader(mux.open()!)) }
  } else {
    mux.onStream = { readers.append(Reader($0)) }
  }
  var offset = 0
  for piece in pieces + [bytes.count] {
    let count = min(piece, bytes.count - offset)
    guard count > 0 else { continue }
    mux.receive(bytes.subdata(in: offset..<(offset + count)))
    offset += count
  }
  var lines = readers.map { "\($0.stream.id): \($0.data.count) bytes \($0.data.hashValue) ended \($0.ended) error \(String(describing: $0.error))" }
  lines.append("open \(mux.streamCount) violations \(violations)")
  return lines.joined(separator: "\n")
}

func framesSplitAnywhere() {
  // What the Mac sends for three streams: data in one frame and in several, an end, a reset, a
  // frame of a kind from the future, and a window.
  var toPhone = Data()
  let recorder = PeerMux(opens: true) { data, done in
    toPhone.append(data)
    done(nil)
  }
  let one = recorder.open()!
  let two = recorder.open()!
  let three = recorder.open()!
  one.write(Data("hello".utf8)) { _ in }
  two.write(noise(1500, seed: 11)) { _ in }
  toPhone.append(frame(0x7F, 2, [1, 2, 3]))
  one.writeEOF()
  three.write(noise(300, seed: 12)) { _ in }
  two.write(Data()) { _ in }
  toPhone.append(PeerMux.windowFrame(stream: 3, credit: 5))
  three.cancel()
  two.write(noise(700, seed: 13)) { _ in }
  let whole = outcome(of: toPhone, opens: false, pieces: [])
  check(whole.contains("1: 5 bytes") && whole.contains("ended true") && whole.contains("2: 2200 bytes") && whole.contains("violations []"), "the iPhone's side reads the Mac's frames as they were meant:\n\(whole)")
  var different = 0
  for split in 1..<toPhone.count where outcome(of: toPhone, opens: false, pieces: [split]) != whole {
    different += 1
  }
  check(different == 0, "\(toPhone.count) bytes from the Mac read the same split at any byte (\(different) splits differ)")
  check(outcome(of: toPhone, opens: false, pieces: Array(repeating: 1, count: toPhone.count)) == whole, "and a byte at a time")
  check(outcome(of: toPhone, opens: false, pieces: Array(repeating: 3, count: toPhone.count / 3)) == whole, "and three bytes at a time")

  // What the iPhone sends back on them.
  var toMac = Data()
  toMac.append(PeerMux.frame(.data, stream: 1, payload: Data("answer".utf8)))
  toMac.append(PeerMux.windowFrame(stream: 2, credit: 4096))
  toMac.append(PeerMux.dataFrames(stream: 2, noise(40000, seed: 14), from: 0, count: 40000))
  toMac.append(frame(0x00, 0, [9]))
  toMac.append(PeerMux.frame(.end, stream: 1))
  toMac.append(PeerMux.frame(.reset, stream: 3))
  toMac.append(PeerMux.frame(.data, stream: 3, payload: Data("dropped".utf8)))
  toMac.append(PeerMux.frame(.data, stream: 2, payload: Data()))
  toMac.append(PeerMux.frame(.end, stream: 2))
  let wholeBack = outcome(of: toMac, opens: true, pieces: [])
  check(wholeBack.contains("1: 6 bytes") && wholeBack.contains("2: 40000 bytes") && wholeBack.contains("3: 0 bytes") && wholeBack.contains("reset") && wholeBack.contains("violations []"), "the Mac's side reads the iPhone's frames as they were meant:\n\(wholeBack)")
  different = 0
  // Every split near a frame's edges, and a spread of the rest: the large frames' middles are all alike.
  for split in 1..<toMac.count where split < 600 || split > toMac.count - 600 || split % 97 == 0 {
    if outcome(of: toMac, opens: true, pieces: [split]) != wholeBack { different += 1 }
  }
  check(different == 0, "the iPhone's bytes read the same wherever they are split (\(different) splits differ)")
  check(outcome(of: toMac, opens: true, pieces: Array(repeating: 1, count: toMac.count)) == wholeBack, "and a byte at a time")
}

func aDyingConnectionFailsItsStreams() {
  let pair = Pair()
  let reading = pair.mac.open()!
  let writing = pair.mac.open()!
  let finished = pair.mac.open()!
  let macReader = Reader(reading)
  let blocked = Written(writing, noise(500_000, seed: 20))
  pair.run()
  // The third stream's far side has sent everything it had; the Mac hasn't read it yet.
  _ = Written(pair.accepted[2], Data("last words".utf8))
  pair.accepted[2].writeEOF()
  pair.run()
  let phoneReader = Reader(pair.accepted[0])

  pair.mac.close()
  check(macReader.error as? PeerMux.Failure == .connectionClosed, "a read waiting when the connection dies fails")
  check(blocked.done && blocked.error as? PeerMux.Failure == .connectionClosed, "and so does a write waiting for credit")
  check(pair.mac.streamCount == 0 && pair.mac.open() == nil, "no stream is left, and none can be opened")
  let after = Written(reading, Data("x".utf8))
  check(after.error != nil, "a write after the connection died fails")
  let late = Reader(finished)
  check(late.data == Data("last words".utf8) && late.ended && late.error == nil, "what a finished stream had received can still be read to its end")
  let wire = pair.toPhone.count
  reading.cancel()
  writing.cancel()
  pair.mac.receive(PeerMux.frame(.data, stream: 1, payload: Data("ignored".utf8)))
  check(pair.toPhone.count == wire, "nothing is sent on a connection that died")

  pair.phone.close()
  check(phoneReader.error as? PeerMux.Failure == .connectionClosed, "the iPhone's streams fail the same way")
  check(pair.phone.streamCount == 0, "and are gone")

  // A stream's completions may let go of other streams while the connection is closing.
  let other = Pair()
  let first = other.mac.open()!
  let second = other.mac.open()!
  first.read(minimum: 1, maximum: 10) { _, _, _ in second.cancel() }
  second.read(minimum: 1, maximum: 10) { _, _, _ in first.cancel() }
  other.mac.close()
  check(other.mac.streamCount == 0, "streams cancelled from inside a failure don't trip the close")
}

func unknownAndMalformedFrames() {
  // Kinds that don't exist yet are skipped, payload and all, even on an open stream.
  let pair = Pair()
  let stream = pair.mac.open()!
  pair.run()
  let reader = Reader(pair.accepted[0])
  pair.phone.receive(frame(0x06, 1, [1, 2, 3, 4]) + frame(0xFF, 99) + frame(0x00, 0, Array(repeating: 7, count: 300)))
  _ = Written(stream, Data("still here".utf8))
  pair.run()
  check(pair.violations.isEmpty && reader.data == Data("still here".utf8), "frames of unknown kinds are skipped and the stream carries on")

  // Frames for streams that aren't there are dropped.
  pair.phone.receive(PeerMux.frame(.data, stream: 50, payload: Data([1])) + PeerMux.frame(.end, stream: 50) + PeerMux.frame(.reset, stream: 51) + PeerMux.windowFrame(stream: 52, credit: 9))
  pair.mac.receive(PeerMux.frame(.data, stream: 50, payload: Data([1])) + PeerMux.frame(.reset, stream: 77))
  check(pair.violations.isEmpty && pair.phone.streamCount == 1 && pair.mac.streamCount == 1, "frames for streams that aren't open are dropped")

  func violates(_ what: String, opens: Bool = false, _ bytes: Data) {
    var violations: [String] = []
    let mux = PeerMux(opens: opens) { _, done in done(nil) }
    mux.onViolation = { violations.append($0) }
    var readers: [Reader] = []
    if opens {
      readers.append(Reader(mux.open()!))
    } else {
      mux.onStream = { readers.append(Reader($0)) }
    }
    mux.receive(bytes)
    // A reader that had seen its stream's end has nothing left to be told.
    let failed = readers.allSatisfy { reader in
      if case .violation = reader.error as? PeerMux.Failure { return true }
      return reader.ended
    }
    check(violations.count == 1 && mux.isClosed && mux.streamCount == 0 && failed, "\(what) ends the connection and fails its streams (\(violations))")
    mux.receive(PeerMux.frame(.open, stream: 900))
    check(violations.count == 1, "and nothing after it is read")
  }
  let open = PeerMux.frame(.open, stream: 1)
  violates("a window frame of the wrong length", open + frame(5, 1, [0, 0, 1]))
  violates("an empty window frame", open + frame(5, 1))
  violates("a stream opened twice", open + open)
  violates("a stream opened with an ID that was passed", PeerMux.frame(.open, stream: 5) + PeerMux.frame(.open, stream: 4))
  violates("stream 0", PeerMux.frame(.open, stream: 0))
  violates("a stream opened by the iPhone", opens: true, PeerMux.frame(.open, stream: 2))
  violates("data after an end", open + PeerMux.frame(.end, stream: 1) + PeerMux.frame(.data, stream: 1, payload: Data([1])))
  violates("credit past what a window frame can carry", opens: true, PeerMux.windowFrame(stream: 1, credit: Int(UInt32.max)) + PeerMux.windowFrame(stream: 1, credit: Int(UInt32.max)))

  // More than the window, sent without waiting for credit.
  var violations: [String] = []
  let flooded = PeerMux(opens: false) { _, done in done(nil) }
  flooded.onViolation = { violations.append($0) }
  var held: PeerMuxStream?
  flooded.onStream = { held = $0 }
  let full = [UInt8](repeating: 1, count: 65535)
  flooded.receive(open)
  for _ in 0..<4 { flooded.receive(frame(2, 1, full)) }
  check(violations.isEmpty && held?.buffered == 4 * 65535, "frames as large as they get are taken up to the window")
  flooded.receive(frame(2, 1, [1, 2, 3, 4, 5]))
  check(violations.count == 1 && flooded.isClosed, "a byte past the window ends the connection (\(violations))")

  // An end twice is harmless, and an open with a payload is still an open.
  let lenient = Pair()
  lenient.phone.receive(frame(1, 1, [1, 2, 3]) + PeerMux.frame(.end, stream: 1) + PeerMux.frame(.end, stream: 1))
  check(lenient.violations.isEmpty && lenient.accepted.count == 1, "an open carrying a payload opens, and a second end is ignored")

  // Noise never crashes, whatever it is taken for.
  var dice = Dice(state: 99)
  for round in 0..<2000 {
    let mux = PeerMux(opens: round % 2 == 0) { _, done in done(nil) }
    var readers: [Reader] = []
    mux.onStream = { readers.append(Reader($0)) }
    if round % 2 == 0 { readers.append(Reader(mux.open()!)) }
    var bytes = noise(1 + dice.roll(400), seed: UInt64(round))
    // Often enough, something that starts like a real frame.
    if round % 3 == 0 { bytes = PeerMux.frame(.open, stream: 1) + frame(UInt8(dice.roll(7)), UInt32(dice.roll(3)), Array(bytes.prefix(dice.roll(40)))) + bytes }
    mux.receive(bytes)
    mux.close()
  }
  check(true, "2000 rounds of noise are survived")
}

func readsDoNotRecurse() {
  // A relay that reads a frame's length and then its body, over and over, from a full buffer:
  // each read is asked for from inside the completion of the one before.
  let pair = Pair()
  let stream = pair.mac.open()!
  let body = noise(PeerMux.initialWindow, seed: 30)
  _ = Written(stream, body)
  stream.writeEOF()
  pair.run()
  var collected = Data()
  var ended = false
  let phoneStream = pair.accepted[0]
  func next() {
    phoneStream.read(minimum: 1, maximum: 1) { data, isComplete, _ in
      if let data { collected.append(data) }
      if isComplete { ended = true } else { next() }
    }
  }
  next()
  check(collected == body && ended, "a window read one byte at a time, each read from inside the last, arrives whole")

  // minimum and maximum are kept to.
  let other = Pair()
  let second = other.mac.open()!
  other.run()
  var got: [Int] = []
  var last = false
  other.accepted[0].read(minimum: 10, maximum: 10) { data, isComplete, _ in
    got.append(data?.count ?? 0)
    last = isComplete
  }
  _ = Written(second, Data(repeating: 1, count: 4))
  other.run()
  check(got.isEmpty, "a read waits for its minimum")
  _ = Written(second, Data(repeating: 1, count: 16))
  other.run()
  check(got == [10] && !last, "and takes no more than its maximum")
  second.writeEOF()
  other.run()
  other.accepted[0].read(minimum: 100, maximum: 100) { data, isComplete, _ in
    got.append(data?.count ?? 0)
    last = isComplete
  }
  check(got == [10, 10] && last, "at the end a read gets what is left, short of its minimum")
  other.accepted[0].read(minimum: 1, maximum: 1) { data, isComplete, error in
    check(data == nil && isComplete && error == nil, "and after that, the end again")
  }
}

func creditComesBackAsItIsRead() {
  // Ten megabytes each way through one stream, read in awkward pieces.
  let pair = Pair()
  var dice = Dice(state: 5)
  pair.pieces = { 1 + dice.roll(30000) }
  let stream = pair.mac.open()!
  let up = noise(10_000_000, seed: 40)
  let down = noise(10_000_000, seed: 41)
  let macReader = Reader(stream, chunk: 12345)
  var phoneReader: Reader?
  pair.onAccept = { accepted in
    phoneReader = Reader(accepted, chunk: 54321)
    _ = Written(accepted, down)
    accepted.writeEOF()
  }
  let written = Written(stream, up)
  stream.writeEOF()
  pair.run()
  check(written.done && phoneReader?.data == up && macReader.data == down, "ten megabytes each way arrive whole")
  check(max(macReader.mostBuffered, phoneReader?.mostBuffered ?? 0) <= PeerMux.initialWindow, "within the window all the way")
  // Credit costs little: far fewer window frames than data frames.
  let overhead = pair.carriedToPhone + pair.carriedToMac - up.count - down.count
  check(overhead < (up.count + down.count) / 500, "framing and credit add under 0.2% (\(overhead) bytes)")
  check(pair.mac.streamCount == 0 && pair.phone.streamCount == 0 && pair.violations.isEmpty, "and the stream is gone")

  // The connection is told when its last stream goes, which is how an idle one is found.
  var emptied = 0
  pair.mac.onEmpty = { emptied += 1 }
  let a = pair.mac.open()!
  let b = pair.mac.open()!
  a.cancel()
  check(emptied == 0, "one stream still open is not empty")
  b.cancel()
  check(emptied == 1, "the last stream going says so")
}

@main
enum Checks {
  static func main() {
    // On a stack as small as a dispatch queue's worker has, which is where this runs in the apps.
    let thread = Thread {
      framesAreAsDocumented()
      aStreamCarriesBytesBothWays()
      manyStreamsAtOnce()
      endsGoOneWay()
      resetsEndBothWays()
      aSlowReaderHoldsOnlyItsWindow()
      framesSplitAnywhere()
      aDyingConnectionFailsItsStreams()
      unknownAndMalformedFrames()
      readsDoNotRecurse()
      creditComesBackAsItIsRead()
      print(failures == 0 ? "multiplexer: ok (\(checks) checks)" : "multiplexer: \(failures) of \(checks) failed")
      exit(failures == 0 ? 0 : 1)
    }
    thread.stackSize = 512 * 1024
    thread.start()
    dispatchMain()
  }
}

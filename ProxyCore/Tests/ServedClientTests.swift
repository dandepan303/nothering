import Foundation
import Network
import Testing
@testable import ProxyCore

private let loopback = NWEndpoint.Host.ipv4(.loopback)

/// Clients the proxy didn't accept itself: a stream that isn't a connection at all (what a stream
/// inside a multiplexed peer connection is to it), and a peer connection whose accepter read its
/// first bytes.
@Suite struct ServedClientTests {
  @Test func servesAStreamThatIsNotAConnection() async throws {
    let (echo, echoPort) = try await startEchoServer()
    defer { echo.cancel() }
    let server = ProxyServer(configuration: .init(port: .any, requiredInterfaceType: nil))
    try await server.start()
    defer { server.stop() }

    let stream = MemoryStream(queue: server.queue)
    server.serve(stream, link: .usb)
    stream.feed(Data([0x05, 0x01, 0x00]))
    #expect(try await stream.written(2) == Data([0x05, 0x00]))
    stream.feed(Data([0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, UInt8(echoPort.rawValue >> 8), UInt8(echoPort.rawValue & 0xFF)]))
    #expect(try await stream.written(10)[1] == 0x00)
    stream.feed(Data("hello".utf8))
    #expect(try await stream.written(5) == Data("hello".utf8))

    let stats = server.currentStats()
    #expect(stats.totalConnections == 1)
    #expect(stats.totalUSBConnections == 1)
    #expect(stats.bytesUp == 5)
    #expect(stats.bytesDown == 5)
  }

  /// A stream ends one way, as a socket does: the far server learns the client has finished, and
  /// its answer still comes back. A peer connection of its own can't do this (see `WholeStream`).
  @Test func answersAStreamThatEndedFirst() async throws {
    let (late, latePort) = try await startAnswerAfterEndServer()
    defer { late.cancel() }
    let server = ProxyServer(configuration: .init(port: .any, requiredInterfaceType: nil))
    try await server.start()
    defer { server.stop() }

    let stream = MemoryStream(queue: server.queue)
    server.serve(stream, link: nil)
    stream.feed(Data([0x05, 0x01, 0x00]))
    _ = try await stream.written(2)
    stream.feed(Data([0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, UInt8(latePort.rawValue >> 8), UInt8(latePort.rawValue & 0xFF)]))
    _ = try await stream.written(10)
    stream.feed(Data("question".utf8))
    stream.end()
    #expect(try await stream.written(15) == Data("got 8, answered".utf8))
    // With both directions finished the session is over, and lets go of the stream.
    #expect(try await eventually { stream.state.cancelled })
    #expect(try await eventually { server.currentStats().activeConnections == 0 })
    // It came over no link of the proxy's own.
    #expect(server.currentStats().totalUSBConnections == 0)
  }

  @Test func cancelsAStreamHandedOverAfterTheProxyStopped() async throws {
    let server = ProxyServer(configuration: .init(port: .any, requiredInterfaceType: nil))
    try await server.start()
    server.stop()
    let stream = MemoryStream(queue: server.queue)
    server.serve(stream, link: nil)
    #expect(try await eventually { stream.state.cancelled })
    #expect(server.currentStats().totalConnections == 0)
  }

  /// The peer link reads a connection's greeting to see whether it asks for multiplexing. When it
  /// doesn't, the session has to read that greeting again, however much of it was taken.
  @Test(arguments: [1, 2, 3])
  func readsAgainWhatTheAccepterRead(taken: Int) async throws {
    let (echo, echoPort) = try await startEchoServer()
    defer { echo.cancel() }
    let server = ProxyServer(configuration: .init(port: .any, requiredInterfaceType: nil))
    try await server.start()
    defer { server.stop() }

    // Stands in for the peer listener: accepts on the proxy's queue, reads the start, hands over.
    let listener = try NWListener(using: .tcp, on: .any)
    listener.newConnectionHandler = { peer in
      peer.start(queue: server.queue)
      peer.receive(minimumIncompleteLength: taken, maximumLength: taken) { data, _, _, _ in
        server.serve(whole: peer, alreadyRead: data ?? Data(), link: .hotspot)
      }
    }
    let port = try await listener.startAndWaitReady()
    defer { listener.cancel() }

    let client = NWConnection(host: loopback, port: port, using: .tcp)
    try await client.startAndWaitReady()
    try await client.sendAsync(Data([0x05, 0x01, 0x00]))
    #expect(try await client.receiveExactly(2) == Data([0x05, 0x00]))
    try await client.sendAsync(Data([0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1, UInt8(echoPort.rawValue >> 8), UInt8(echoPort.rawValue & 0xFF)]))
    #expect(try await client.receiveExactly(10)[1] == 0x00)
    try await client.sendAsync(Data("ping".utf8))
    #expect(try await client.receiveExactly(4) == Data("ping".utf8))
    #expect(server.currentStats().totalHotspotConnections == 1)
    client.cancel()
    #expect(try await eventually { server.currentStats().activeConnections == 0 })
  }
}

// MARK: - Helpers

/// A `ByteStream` held in memory. The proxy uses it on its queue; the test feeds and watches it
/// from outside.
private final class MemoryStream: ByteStream, @unchecked Sendable {
  struct State {
    var written = Data()
    var wroteEOF = false
    var cancelled = false
  }

  private let queue: DispatchQueue
  private let lock = NSLock()
  private var watched = State()
  // On the proxy's queue
  private var buffer = Data()
  private var ended = false
  private var pending: (minimum: Int, maximum: Int, completion: (Data?, Bool, Error?) -> Void)?

  init(queue: DispatchQueue) {
    self.queue = queue
  }

  var state: State { lock.withLock { watched } }

  func feed(_ data: Data) {
    queue.async { [self] in
      buffer.append(data)
      fulfill()
    }
  }

  func end() {
    queue.async { [self] in
      ended = true
      fulfill()
    }
  }

  /// The next `count` bytes the proxy wrote.
  func written(_ count: Int) async throws -> Data {
    let deadline = ContinuousClock.now + .seconds(5)
    while true {
      let taken: Data? = lock.withLock {
        guard watched.written.count >= count else { return nil }
        let head = Data(watched.written.prefix(count))
        watched.written = Data(watched.written.dropFirst(count))
        return head
      }
      if let taken { return taken }
      guard ContinuousClock.now < deadline else { throw NWError.posix(.ETIMEDOUT) }
      try await Task.sleep(for: .milliseconds(5))
    }
  }

  func read(minimum: Int, maximum: Int, completion: @escaping (Data?, Bool, Error?) -> Void) {
    pending = (minimum, maximum, completion)
    fulfill()
  }

  func write(_ data: Data, completion: @escaping (Error?) -> Void) {
    lock.withLock { watched.written.append(data) }
    queue.async { completion(nil) }
  }

  func writeEOF() {
    lock.withLock { watched.wroteEOF = true }
  }

  func cancel() {
    lock.withLock { watched.cancelled = true }
    pending = nil
  }

  private func fulfill() {
    guard let request = pending, buffer.count >= request.minimum || ended else { return }
    pending = nil
    let chunk = Data(buffer.prefix(request.maximum))
    buffer = Data(buffer.dropFirst(chunk.count))
    request.completion(chunk.isEmpty ? nil : chunk, ended && buffer.isEmpty, nil)
  }
}

/// A server that says nothing until its client has finished sending, then answers and closes.
private func startAnswerAfterEndServer() async throws -> (NWListener, NWEndpoint.Port) {
  let listener = try NWListener(using: .tcp, on: .any)
  let queue = DispatchQueue(label: "late")
  listener.newConnectionHandler = { connection in
    connection.start(queue: queue)
    var count = 0
    func read() {
      connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
        count += data?.count ?? 0
        if isComplete {
          connection.send(content: Data("got \(count), answered".utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
          })
        } else if error != nil {
          connection.cancel()
        } else {
          read()
        }
      }
    }
    read()
  }
  return (listener, try await listener.startAndWaitReady())
}

private extension NWListener {
  func startAndWaitReady() async throws -> NWEndpoint.Port {
    try await withCheckedThrowingContinuation { continuation in
      stateUpdateHandler = { [weak self] state in
        switch state {
        case .ready:
          self?.stateUpdateHandler = nil
          continuation.resume(returning: self!.port!)
        case let .failed(error):
          self?.stateUpdateHandler = nil
          continuation.resume(throwing: error)
        default:
          break
        }
      }
      start(queue: DispatchQueue(label: "listener"))
    }
  }
}

private func eventually(_ condition: () -> Bool) async throws -> Bool {
  let deadline = ContinuousClock.now + .seconds(2)
  while !condition() {
    guard ContinuousClock.now < deadline else { return false }
    try await Task.sleep(for: .milliseconds(10))
  }
  return true
}

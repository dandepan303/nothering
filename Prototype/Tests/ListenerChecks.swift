import Darwin
import Foundation

// Checks for LocalListener, run by Tests/run.sh: a client that can't be taken off the local
// port, because the process has no file descriptor left for it, is reported (the system drops
// it), and the listener goes on taking clients once there is room again.

var failed = 0
var checks = 0
func check(_ condition: Bool, _ what: String) {
  checks += 1
  if !condition {
    failed += 1
    print("FAILED: \(what)")
  }
}

let lock = NSLock()
var taken: [Int32] = []
var refused: [Int32] = []

func wait(_ seconds: TimeInterval, until condition: () -> Bool) -> Bool {
  let deadline = Date().addingTimeInterval(seconds)
  while Date() < deadline {
    if lock.withLock(condition) { return true }
    usleep(10000)
  }
  return lock.withLock(condition)
}

/// A socket that isn't connected yet: making it takes a descriptor, like the connection does.
func client() -> Int32 {
  let fd = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
  _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
  return fd
}

func connect(_ fd: Int32, port: UInt16) {
  var address = sockaddr_in()
  address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
  address.sin_family = sa_family_t(AF_INET)
  address.sin_addr.s_addr = inet_addr("127.0.0.1")
  address.sin_port = port.bigEndian
  _ = withUnsafePointer(to: &address) {
    $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
  }
}

@main
enum Checks {
  static func main() {
    // A small limit, so that running out takes a few dozen descriptors, not thousands.
    var limit = rlimit()
    getrlimit(RLIMIT_NOFILE, &limit)
    limit.rlim_cur = 64
    setrlimit(RLIMIT_NOFILE, &limit)

    let port: UInt16 = 21095
    let listener: LocalListener
    do {
      listener = try LocalListener(port: port, onAccept: { fd in lock.withLock { taken.append(fd) } },
                                   onFailure: { code in lock.withLock { refused.append(code) } })
    } catch {
      print("listener: FAILED  can't listen on \(port): \(error)")
      exit(1)
    }

    let first = client()
    connect(first, port: port)
    check(wait(2) { taken.count == 1 }, "a client is taken off the port")
    check(lock.withLock { refused.isEmpty }, "with nothing to report")

    // Every descriptor the process may have is used up, and then a client arrives.
    let second = client()
    var fillers: [Int32] = []
    while true {
      let fd = open("/dev/null", O_RDONLY)
      if fd < 0 { break }
      fillers.append(fd)
    }
    check(errno == EMFILE && !fillers.isEmpty, "the process runs out of file descriptors (\(fillers.count) more were to be had)")
    connect(second, port: port)
    check(wait(2) { !refused.isEmpty }, "a client that can't be taken is reported")
    check(lock.withLock { refused.first } == EMFILE, "with the reason: too many open files")
    usleep(500_000)
    check(lock.withLock { refused.count } == 1, "once: the system drops it, and it isn't asked for again (\(lock.withLock { refused.count }))")
    check(lock.withLock { taken.count } == 1, "nothing was taken")
    // What the client sees: its connection is closed on it, at once, not left to time out.
    var byte: UInt8 = 0
    let got = recv(second, &byte, 1, 0)
    check(got == 0 || (got < 0 && errno != EAGAIN), "the client's connection is closed on it (\(got), errno \(errno))")

    // A burst of clients with no room: each is reported, and the listener gets through them.
    let burst = (0..<4).map { _ -> Int32 in
      let fd = fillers.removeLast()
      close(fd)
      return client()
    }
    for fd in burst {
      connect(fd, port: port)
    }
    check(wait(2) { refused.count == 5 }, "four more with no room: each is reported (\(lock.withLock { refused.count - 1 }))")

    // Room again: the next clients are taken as before.
    for fd in burst + fillers.prefix(8) {
      close(fd)
    }
    let third = client()
    connect(third, port: port)
    check(wait(1) { taken.count == 2 }, "once there is room, the next client is taken")
    let fourth = client()
    connect(fourth, port: port)
    check(wait(1) { taken.count == 3 }, "and the one after it")
    check(lock.withLock { refused.count } == 5, "with nothing more to report")

    listener.stop()
    print(failed == 0 ? "listener: ok (\(checks) checks)" : "listener: \(failed) of \(checks) failed")
    exit(failed == 0 ? 0 : 1)
  }
}

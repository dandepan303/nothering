import Foundation

// Checks for DatagramTranslation, run by Tests/run.sh.

var failures = 0
func check(_ condition: Bool, _ what: String) {
  if !condition {
    failures += 1
    print("FAILED: \(what)")
  }
}

func runTranslationChecks() -> Int {
  // An IPv4 datagram: the 3-byte header goes, a 2-byte length comes.
  let ipv4: [UInt8] = [0, 0, 0, 0x01, 1, 2, 3, 4, 0x00, 0x35, 0xAA, 0xBB]
  check(DatagramTranslation.frame(fromDatagram: ipv4[...]) ?? [] == [0x00, 0x09, 0x01, 1, 2, 3, 4, 0x00, 0x35, 0xAA, 0xBB], "IPv4 datagram becomes a frame")

  // A name as the destination, read out of the middle of a larger buffer, as the socket code does.
  let name: [UInt8] = [0, 0, 0, 0x03, 3] + Array("a.b".utf8) + [0x01, 0xBB, 0x7F]
  let buffer = [0xEE] + name + [0xEE, 0xEE]
  check(DatagramTranslation.frame(fromDatagram: buffer[1..<(1 + name.count)]) ?? [] == [0x00, UInt8(name.count - 3)] + name.dropFirst(3), "a slice of a buffer is read from its own start")

  // Fragments aren't supported, and a datagram needs a destination.
  check(DatagramTranslation.frame(fromDatagram: [0, 0, 1, 0x01, 1, 2, 3, 4, 0, 53, 9][...]) == nil, "a fragment is dropped")
  check(DatagramTranslation.frame(fromDatagram: [0, 0, 0, 0x01, 1, 2, 3][...]) == nil, "a datagram too short for an address is dropped")

  // The largest payload a frame can announce, and one byte more.
  let most = [UInt8](repeating: 7, count: Int(UInt16.max))
  check(DatagramTranslation.frame(fromDatagram: ([0, 0, 0] + most)[...])?.prefix(2) == [0xFF, 0xFF], "the largest frame announces 65535")
  check(DatagramTranslation.frame(fromDatagram: ([0, 0, 0] + most + [7])[...]) == nil, "a datagram past 65535 bytes is dropped")

  // And back: the frame's body gets the 3-byte header, so a round trip returns the datagram.
  let frame = DatagramTranslation.frame(fromDatagram: ipv4[...])!
  check(DatagramTranslation.bodyLength(Array(frame.prefix(2))) == frame.count - 2, "the prefix is the length of the rest")
  check(DatagramTranslation.datagram(fromFrameBody: Array(frame.dropFirst(2))) == ipv4, "a frame's body becomes the datagram again")

  check(DatagramTranslation.request == [0x05, 0x83, 0x00, 0x01, 0, 0, 0, 0, 0, 0], "the request is command 0x83")
  return failures
}

@main
enum Checks {
  static func main() {
    let failed = runTranslationChecks()
    print(failed == 0 ? "translation: ok" : "translation: \(failed) failed")
    exit(failed == 0 ? 0 : 1)
  }
}

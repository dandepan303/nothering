/// UDP between a SOCKS5 client and the iPhone's proxy.
///
/// Clients ask for UDP the standard way (UDP ASSOCIATE, datagrams on a UDP port), but the links to
/// the iPhone only carry streams, so its proxy takes UDP inside the TCP connection instead:
/// Nothering's command 0x83, one length-prefixed frame per datagram. A SOCKS5 datagram and one of
/// those frames carry the same thing (address type, address, port, payload), so translating is
/// trading the datagram's 3-byte header for the frame's 2-byte length, and back.
enum DatagramTranslation {
  /// The request that opens a framed-UDP session (its address is ignored).
  static let request: [UInt8] = [0x05, 0x83, 0x00, 0x01, 0, 0, 0, 0, 0, 0]

  /// A client's datagram, "RSV RSV FRAG | ATYP address port payload", as a frame for the iPhone:
  /// "length | ATYP address port payload". Nil for what can't be sent on: a fragment (they aren't
  /// supported), or a datagram too short to name a destination.
  static func frame(fromDatagram datagram: ArraySlice<UInt8>) -> [UInt8]? {
    // 3 header bytes, then at least an address type, one address byte and a port.
    guard datagram.count > 7, datagram[datagram.startIndex + 2] == 0x00 else { return nil }
    let body = datagram.dropFirst(3)
    guard body.count <= Int(UInt16.max) else { return nil }
    return [UInt8(body.count >> 8), UInt8(body.count & 0xFF)] + body
  }

  /// The length a frame's 2-byte prefix announces.
  static func bodyLength(_ prefix: [UInt8]) -> Int {
    Int(prefix[0]) << 8 | Int(prefix[1])
  }

  /// A frame from the iPhone, without its length, as the datagram the client expects.
  static func datagram(fromFrameBody body: [UInt8]) -> [UInt8] {
    [0x00, 0x00, 0x00] + body
  }
}

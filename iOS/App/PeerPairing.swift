import CryptoKit
import Foundation
import Security

/// What a Mac and an iPhone share once they are paired: a key only the two of them hold. The Mac
/// makes it and shows it as a QR code, the iPhone scans that, and from then on the key is what
/// lets the Mac in over the radio, which is open to anyone nearby. The Mac link tool, and the Mac
/// app that shows the code, compile this same file.
///
/// The code is text: `nothering-pair:1:<ID>:<key>:<name>`, with the key and the Mac's name in
/// URL-safe base64 without padding. The ID is the first four bytes of a hash of the key, in hex.
/// It names the key in the TLS handshake, where it is sent in the clear, so an iPhone can hold
/// several pairings and tell which Mac is knocking; and since it follows from the key, a code
/// that was misread doesn't parse.
struct PeerPairing: Equatable {
  enum Unreadable: Error, Equatable {
    /// Some other QR code, not one of these.
    case notAPairing
    /// A pairing code from a version this build doesn't know.
    case otherVersion(String)
    /// It starts like a pairing code, and something in it is wrong.
    case malformed(String)
  }

  static let scheme = "nothering-pair"
  static let version = "1"
  static let keyLength = 32
  /// The most a name may take, in UTF-8 bytes.
  static let nameLimit = 64

  /// 32 random bytes.
  let key: Data
  /// What the Mac calls itself, to show on the iPhone. May be empty.
  let name: String
  /// Eight hex digits that follow from the key.
  let id: String

  /// Nil unless `key` is 32 bytes. The name is cut to what a code may carry.
  init?(key: Data, name: String) {
    guard key.count == Self.keyLength else { return nil }
    self.key = Data(key)
    self.name = Self.fitted(name)
    id = Self.id(of: self.key)
  }

  /// A new pairing, with a key from the system's random number generator.
  static func generate(name: String) -> PeerPairing {
    var bytes = [UInt8](repeating: 0, count: keyLength)
    let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
    precondition(status == errSecSuccess, "no random bytes for a pairing key")
    return PeerPairing(key: Data(bytes), name: name)!
  }

  // MARK: The code

  /// The text of the QR code. It is the key: whoever reads it is paired.
  var code: String {
    [Self.scheme, Self.version, id, Self.encode(key), Self.encode(Data(name.utf8))].joined(separator: ":")
  }

  /// Reads a code, as scanned. Anything but a well-formed code of this version is refused.
  init(code: String) throws {
    let fields = code.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
    guard fields.first == Self.scheme else { throw Unreadable.notAPairing }
    guard fields.count >= 2 else { throw Unreadable.malformed("no version") }
    guard fields[1] == Self.version else { throw Unreadable.otherVersion(fields[1]) }
    guard fields.count == 5 else { throw Unreadable.malformed("\(fields.count) fields, not 5") }
    guard let key = Self.decode(fields[3]), key.count == Self.keyLength else { throw Unreadable.malformed("the key isn't \(Self.keyLength) bytes") }
    guard let nameBytes = Self.decode(fields[4]), nameBytes.count <= Self.nameLimit, let name = String(data: nameBytes, encoding: .utf8), Self.fitted(name) == name else {
      throw Unreadable.malformed("the name can't be read")
    }
    guard fields[2] == Self.id(of: key) else { throw Unreadable.malformed("the ID doesn't belong to the key") }
    self.key = key
    self.name = name
    id = fields[2]
  }

  // MARK: TLS

  /// What the TLS handshake calls the key. Sent in the clear.
  var identity: Data { Data(id.utf8) }

  /// The TLS pre-shared key. Derived, so the pairing key itself is never what a handshake uses.
  var presharedKey: Data {
    Data(HMAC<SHA256>.authenticationCode(for: Data("nothering-p2p".utf8), using: SymmetricKey(data: key)))
  }

  // MARK: Pieces

  static func id(of key: Data) -> String {
    SHA256.hash(data: Data("nothering-pair-id".utf8) + key).prefix(4).map { String(format: "%02x", $0) }.joined()
  }

  /// A name as a code may carry it: no control characters, and no longer than the limit.
  private static func fitted(_ name: String) -> String {
    var fitted = ""
    var length = 0
    for character in name.trimmingCharacters(in: .whitespacesAndNewlines) {
      guard !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { continue }
      length += character.utf8.count
      guard length <= nameLimit else { break }
      fitted.append(character)
    }
    return fitted
  }

  private static func encode(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  /// Strict: only the URL-safe alphabet, no padding, and only the one spelling `encode` gives.
  private static func decode(_ text: String) -> Data? {
    guard text.utf8.allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 >= 0x41 && $0 <= 0x5A) || ($0 >= 0x61 && $0 <= 0x7A) || $0 == 0x2D || $0 == 0x5F }) else { return nil }
    var padded = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while padded.count % 4 != 0 { padded += "=" }
    guard let data = Data(base64Encoded: padded), encode(data) == text else { return nil }
    return data
  }
}

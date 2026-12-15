import Foundation
import Security

/// The pairings this iPhone holds, in the Keychain. They stay on this device: an item kept
/// "this device only" isn't synced, and doesn't come along when a backup is put on another
/// iPhone. It can be read once the iPhone has been unlocked after a restart, since the proxy
/// runs, and may be restarted, while the iPhone is locked.
///
/// Each pairing is an item of its own, named by the pairing's ID, so more than one Mac fits.
/// For now the app keeps one: pairing with a Mac takes the place of the pairing before.
enum PairingStore {
  struct Failure: LocalizedError {
    let status: OSStatus

    var errorDescription: String? {
      let reason = SecCopyErrorMessageString(status, nil) as String? ?? "error \(status)"
      return String(localized: "The pairing couldn't be saved: \(reason)")
    }
  }

  private static let service = "nothering-pairing"

  private static func query(id: String? = nil) -> [CFString: Any] {
    var query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: service]
    if let id { query[kSecAttrAccount] = id }
    return query
  }

  /// Every pairing kept, oldest first.
  static func all() -> [PeerPairing] {
    var listing = query()
    listing[kSecMatchLimit] = kSecMatchLimitAll
    listing[kSecReturnAttributes] = true
    var found: CFTypeRef?
    guard SecItemCopyMatching(listing as CFDictionary, &found) == errSecSuccess, let items = found as? [[CFString: Any]] else { return [] }
    let ids = items
      .sorted { ($0[kSecAttrCreationDate] as? Date ?? .distantPast) < ($1[kSecAttrCreationDate] as? Date ?? .distantPast) }
      .compactMap { $0[kSecAttrAccount] as? String }
    return ids.compactMap(pairing)
  }

  private static func pairing(id: String) -> PeerPairing? {
    var item = query(id: id)
    item[kSecMatchLimit] = kSecMatchLimitOne
    item[kSecReturnData] = true
    var found: CFTypeRef?
    guard SecItemCopyMatching(item as CFDictionary, &found) == errSecSuccess, let data = found as? Data, let code = String(data: data, encoding: .utf8) else { return nil }
    return try? PeerPairing(code: code)
  }

  /// Keeps `pairing`, in place of whatever was kept before.
  static func replace(with pairing: PeerPairing) throws {
    var item = query(id: pairing.id)
    // The code is the whole pairing: the key, and the Mac's name.
    item[kSecValueData] = Data(pairing.code.utf8)
    item[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
    item[kSecAttrLabel] = "Nothering pairing"
    SecItemDelete(query(id: pairing.id) as CFDictionary)
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { throw Failure(status: status) }
    // Only once the new one is in: a pairing that couldn't be saved leaves the old one working.
    for other in all() where other.id != pairing.id {
      remove(other)
    }
  }

  static func remove(_ pairing: PeerPairing) {
    SecItemDelete(query(id: pairing.id) as CFDictionary)
  }
}

import Foundation
import Network
import Vision

// Checks for PeerPairing and the keys made from it, run by Tests/run.sh.
//
//   pairing-checks                  run the checks
//   pairing-checks --pair CODE KEY  pair a stand-in iPhone and a link, for the rest of the suite:
//                                   makes a pairing as the Mac app does, writes its code (what the
//                                   QR code says, for the stand-in to read as the iPhone app does)
//                                   to CODE, and the same line, which is the Mac's key file, to KEY
//   pairing-checks --keys FILE      what the link makes of a key file: its keys' names, in order
//   pairing-checks --read-picture PNG CODE
//                                   read the QR code in a picture of what the Mac app shows, as
//                                   the iPhone's camera would, and check it against the file CODE

var failures = 0
var checks = 0
func check(_ condition: Bool, _ what: String) {
  checks += 1
  if !condition {
    failures += 1
    print("FAILED: \(what)")
  }
}

func hex(_ data: Data) -> String {
  data.map { String(format: "%02x", $0) }.joined()
}

func refusal(_ code: String) -> PeerPairing.Unreadable? {
  do {
    _ = try PeerPairing(code: code)
    return nil
  } catch {
    return error as? PeerPairing.Unreadable
  }
}

func isMalformed(_ code: String) -> Bool {
  if case .malformed = refusal(code) { return true }
  return false
}

// MARK: - The pairing and its code

func keysAndIDs() {
  let pairing = PeerPairing.generate(name: "Dean's Mac")
  check(pairing.key.count == 32, "a new pairing has a 32-byte key")
  check(pairing.id.count == 8 && pairing.id.allSatisfy { "0123456789abcdef".contains($0) }, "and an ID of eight hex digits (\(pairing.id))")
  check(pairing.id == PeerPairing.id(of: pairing.key), "which follows from the key")
  check(pairing.name == "Dean's Mac", "and keeps the Mac's name")

  var keys = Set<Data>()
  var ids = Set<String>()
  var ones = 0
  for _ in 0..<2000 {
    let pairing = PeerPairing.generate(name: "")
    keys.insert(pairing.key)
    ids.insert(pairing.id)
    ones += pairing.key.reduce(0) { $0 + $1.nonzeroBitCount }
  }
  check(keys.count == 2000, "2000 pairings have 2000 different keys")
  check(ids.count >= 1999, "and, but for chance, as many IDs (\(ids.count))")
  // 512000 bits, half of them set, give or take what chance allows (six standard deviations).
  check(abs(ones - 256_000) < 2200, "whose bits are set about half the time (\(ones) of 512000)")

  check(PeerPairing(key: Data(count: 31), name: "") == nil && PeerPairing(key: Data(count: 33), name: "") == nil, "a key of another length is no pairing")

  // The same on every Mac and iPhone, in every build: worked out apart from this code.
  let known = PeerPairing(key: Data(0..<32), name: "Dean's Mac")!
  check(known.id == "8036e37d", "a known key has its known ID (\(known.id))")
  check(known.code == "nothering-pair:1:8036e37d:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8:RGVhbidzIE1hYw", "and its known code (\(known.code))")
  check(hex(known.presharedKey) == "6ea5fffa9537296cb357fbd1a16c7be88c54cf20389c3dd50b57873264c54950", "and its known TLS key")
  check(known.identity == Data("8036e37d".utf8), "which TLS calls by the ID")
  check(known.presharedKey != known.key, "the TLS key is not the pairing key itself")
}

func codesRoundTrip() {
  for name in ["Dean's Mac", "", "HP Pavillion", "맥북 프로", "a:b:c", "💻 Studio", "  padded  ", String(repeating: "x", count: 64)] {
    let pairing = PeerPairing.generate(name: name)
    let code = pairing.code
    let fields = code.split(separator: ":", omittingEmptySubsequences: false)
    check(fields.count == 5 && fields[0] == "nothering-pair" && fields[1] == "1" && fields[2] == pairing.id, "a code has five fields: what it is, its version, the ID, the key, the name")
    check(fields[3].count == 43, "the key takes 43 characters")
    check(code.unicodeScalars.allSatisfy { $0.isASCII && ($0.properties.isAlphabetic || "0123456789:-_".unicodeScalars.contains($0)) }, "a code is letters, digits, and : - _ only (\(name))")
    let read = try? PeerPairing(code: code)
    check(read == pairing, "a code reads back as the pairing it was made from (\(name))")
    check(read?.presharedKey == pairing.presharedKey && read?.identity == pairing.identity, "so both ends hold the same TLS key under the same name")
    check((try? PeerPairing(code: "  \(code)\n")) == pairing, "space around a code doesn't matter")
  }

  // A name is cut to what fits, and loses what can't be shown.
  let long = PeerPairing.generate(name: String(repeating: "é", count: 100))
  check(long.name.utf8.count <= 64 && long.name.count == 32, "a long name is cut at a character, within 64 bytes")
  check((try? PeerPairing(code: long.code)) == long, "and still reads back")
  check(PeerPairing.generate(name: "line\none\u{07}").name == "lineone", "control characters are left out of a name")
}

func codesAreRefused() {
  let pairing = PeerPairing(key: Data(0..<32), name: "Dean's Mac")!
  let code = pairing.code
  let fields = code.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
  func with(_ index: Int, _ value: String) -> String {
    var changed = fields
    changed[index] = value
    return changed.joined(separator: ":")
  }

  // Not one of these at all.
  for other in ["", "hello", "https://example.com", "WIFI:S:home;T:WPA;P:secret;;", "nothering-pairing:1:x", "NOTHERING-PAIR:1:8036e37d:AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8:", "x" + code, ":" + code] {
    check(refusal(other) == .notAPairing, "\"\(other.prefix(30))\" is not a pairing code")
  }
  // Of another version, which is said, so the app can say which side to update.
  check(refusal(with(1, "2")) == .otherVersion("2"), "a code of version 2 is refused as that")
  check(refusal(with(1, "0")) == .otherVersion("0") && refusal(with(1, "")) == .otherVersion("") && refusal(with(1, "01")) == .otherVersion("01"), "and so is any version but 1")
  check(refusal("nothering-pair:2") == .otherVersion("2"), "whatever else it holds")
  // Damaged.
  check(isMalformed("nothering-pair"), "a code that stops after its name is malformed")
  check(isMalformed("nothering-pair:1") && isMalformed("nothering-pair:1:8036e37d") && isMalformed(fields.dropLast().joined(separator: ":")), "too few fields are malformed")
  check(isMalformed(code + ":") && isMalformed(code + ":extra"), "too many fields are malformed")
  check(isMalformed(with(2, "8036e37e")) && isMalformed(with(2, "8036E37D")) && isMalformed(with(2, "")) && isMalformed(with(2, "8036e37d0")), "an ID that isn't the key's is malformed")
  check(isMalformed(with(3, "")) && isMalformed(with(3, String(fields[3].dropLast()))) && isMalformed(with(3, fields[3] + "A")), "a key of another length is malformed")
  check(isMalformed(with(3, fields[3] + "=")), "padding is malformed")
  check(isMalformed(with(3, "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh+")) && isMalformed(with(3, "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh/")), "the other base64 alphabet is malformed")
  check(isMalformed(with(3, "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh9")), "a key spelled with stray bits is malformed")
  check(isMalformed(with(3, "AAECAwQFBgcICQoLDA0ODxAREhMU RYXGBkaGxwdHh8")), "a space inside the key is malformed")
  check(isMalformed(with(4, "!!!")) && isMalformed(with(4, "_w")) && isMalformed(with(4, "gA")), "a name that isn't base64 of UTF-8 is malformed")
  check(isMalformed(with(4, Data(repeating: 0x61, count: 65).base64EncodedString().replacingOccurrences(of: "=", with: ""))), "a name past 64 bytes is malformed")
  check(isMalformed(with(4, "YQph")), "a name with a line break in it is malformed")

  // A code misread in any one character of its key or ID doesn't pass for another pairing.
  var passed = 0
  let characters = Array(code)
  let start = code.distance(from: code.startIndex, to: code.range(of: ":1:")!.upperBound)
  let end = start + 8 + 1 + 43
  for index in start..<end where characters[index] != ":" {
    for replacement in ["A", "b", "7", "_"] where String(characters[index]) != replacement {
      var changed = characters
      changed[index] = Character(replacement)
      if (try? PeerPairing(code: String(changed))) != nil { passed += 1 }
    }
  }
  check(passed == 0, "no single wrong character in the ID or the key is taken for a pairing (\(passed) were)")
}

// MARK: - Keys

func keyFiles() {
  let pairing = PeerPairing(key: Data(0..<32), name: "Dean's Mac")!
  let other = PeerPairing.generate(name: "")
  let secret = "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff"

  let old = PeerTransport.Key(oldSecret: secret)
  // As the builds from before pairing derive it, worked out apart from this code: the installed
  // key of a Mac set up then has to go on working with an iPhone still on that build.
  check(hex(old.presharedKey) == "c8e566e005ffcd25307c9da6ce461dfb331cba290e968ac30bdc7fdf06586431" && old.identity == Data("nothering-p2p".utf8), "the old secret gives the TLS key and name the old builds use")
  check(old.label == "old" && PeerTransport.Key(pairing).label == "8036e37d", "keys are called by their pairing's ID, or \"old\"")

  var read = PeerTransport.keys(inFile: secret + "\n")
  check(read.keys == [old] && read.unreadable == 0, "a key file from before pairing holds the old key")
  read = PeerTransport.keys(inFile: pairing.code + "\n")
  check(read.keys == [PeerTransport.Key(pairing)] && read.unreadable == 0, "a key file with a pairing's code holds the pairing's key")
  read = PeerTransport.keys(inFile: pairing.code + "\n" + secret + "\n")
  check(read.keys == [PeerTransport.Key(pairing), old], "a pairing above the old secret gives both, the pairing first")
  read = PeerTransport.keys(inFile: "\n  " + other.code + "  \r\n\n" + pairing.code + "\n")
  check(read.keys == [PeerTransport.Key(other), PeerTransport.Key(pairing)], "blank lines and space around a line don't matter")
  read = PeerTransport.keys(inFile: "nothering-pair:1:damaged\n" + secret + "\nnothering-pair:2:8036e37d:x:y\n")
  check(read.keys == [old] && read.unreadable == 2, "a line that looks like a pairing and isn't one is left out, and counted")
  read = PeerTransport.keys(inFile: "\n\n")
  check(read.keys.isEmpty && read.unreadable == 0, "an empty key file holds no key")
}

func whichKeyForWhichPhone() {
  let pairing = PeerTransport.Key(PeerPairing.generate(name: ""))
  let other = PeerTransport.Key(PeerPairing.generate(name: ""))
  let old = PeerTransport.Key(oldSecret: "secret")
  let ids = { (keys: [PeerTransport.Key]) in PeerTransport.advertisement(of: keys).map { PeerTransport.advertisedIDs(in: .bonjour($0)) ?? ["?"] } }

  // What an iPhone advertises.
  check(ids([pairing]) == [pairing.id!], "an iPhone advertises the ID of its pairing")
  check(ids([pairing, other]) == [pairing.id!, other.id!], "and of every pairing, when it has more than one")
  check(PeerTransport.advertisement(of: [old]) == nil && PeerTransport.advertisement(of: []) == nil, "an iPhone from before pairing advertises nothing")
  check(PeerTransport.advertisedIDs(in: .none) == nil && PeerTransport.advertisedIDs(in: .bonjour(NWTXTRecord())) == nil, "which reads as no pairing named")
  check(PeerTransport.advertisement(of: [pairing])?.dictionary == ["keys": pairing.id!], "what is advertised is the ID and nothing else")

  // Which key a Mac tries.
  let paired = [pairing]
  let transition = [pairing, old] // a Mac set up before pairing, paired since
  check(PeerTransport.candidates(among: paired, for: [pairing.id!]) == [0], "a paired Mac uses its pairing with the iPhone that names it")
  check(PeerTransport.candidates(among: paired, for: [other.id!, pairing.id!]) == [0], "also when the iPhone names other Macs' pairings too")
  check(PeerTransport.candidates(among: paired, for: [other.id!]).isEmpty, "an iPhone that names only other pairings is not this Mac's")
  check(PeerTransport.candidates(among: paired, for: []).isEmpty, "nor is one that names none")
  check(PeerTransport.candidates(among: transition, for: [pairing.id!]) == [0], "a Mac that still holds the old secret uses its pairing with an iPhone that names it")
  check(PeerTransport.candidates(among: transition, for: [other.id!]).isEmpty, "and doesn't offer the old secret to an iPhone that is paired with another Mac")
  check(PeerTransport.candidates(among: transition, for: nil) == [1, 0], "with an iPhone that names nothing it uses the old secret, and after that the pairing")
  check(PeerTransport.candidates(among: [old], for: nil) == [0], "a Mac from before pairing uses the old secret with an iPhone from before pairing")
  check(PeerTransport.candidates(among: [old], for: [pairing.id!]).isEmpty, "and has nothing for a paired iPhone")
  check(PeerTransport.candidates(among: paired, for: nil) == [0], "a paired Mac tries its pairing where nothing is named: the record may be late")
}

/// Whether a client with `key` gets a TLS connection to a listener that holds `listening`.
func connects(_ key: PeerTransport.Key, to listening: [PeerTransport.Key]) -> Bool {
  let queue = DispatchQueue(label: "handshake")
  let done = DispatchSemaphore(value: 0)
  var result = false
  guard let listener = try? NWListener(using: PeerTransport.listenerParameters(keys: listening), on: .any) else { return false }
  listener.newConnectionHandler = { peer in
    peer.stateUpdateHandler = { state in
      if case .ready = state { peer.send(content: Data("paired".utf8), completion: .contentProcessed { _ in }) }
    }
    peer.start(queue: queue)
  }
  var client: NWConnection?
  listener.stateUpdateHandler = { state in
    guard case .ready = state, client == nil, let port = listener.port else { return }
    let connection = NWConnection(host: "127.0.0.1", port: port, using: PeerTransport.parameters(keys: [key]))
    client = connection
    connection.stateUpdateHandler = { state in
      switch state {
      case .ready:
        // Only a peer with the same key can have sent what decrypts to this.
        connection.receive(minimumIncompleteLength: 6, maximumLength: 6) { data, _, _, _ in
          result = data == Data("paired".utf8)
          done.signal()
        }
      case .failed(let error), .waiting(let error):
        result = false
        // To an address, unlike to a Bonjour service, a refused key shows at once, as a TLS error.
        if case .tls = error {} else { print("  (not refused for its key: \(error))") }
        connection.stateUpdateHandler = nil
        done.signal()
      default:
        break
      }
    }
    connection.start(queue: queue)
  }
  listener.start(queue: queue)
  let finished = done.wait(timeout: .now() + 5) == .success
  queue.sync {
    client?.cancel()
    listener.cancel()
  }
  return finished && result
}

func handshakes() {
  let mac = PeerPairing.generate(name: "This Mac")
  let second = PeerPairing.generate(name: "Another Mac")
  let stranger = PeerPairing.generate(name: "Someone else's")
  // What the iPhone holds is what it read off the Mac's screen.
  guard let scanned = try? PeerPairing(code: mac.code), let scannedSecond = try? PeerPairing(code: second.code) else {
    return check(false, "a code reads back")
  }
  let macKey = PeerTransport.Key(mac)
  check(connects(macKey, to: [PeerTransport.Key(scanned)]), "TLS: a Mac gets through to the iPhone that scanned its code")
  check(!connects(PeerTransport.Key(stranger), to: [PeerTransport.Key(scanned)]), "TLS: a Mac with another pairing doesn't")
  // The right name with the wrong key, which is what guessing an ID off the air would give.
  let impostor = PeerTransport.Key(identity: macKey.identity, presharedKey: PeerTransport.Key(stranger).presharedKey, id: mac.id)
  check(!connects(impostor, to: [PeerTransport.Key(scanned)]), "TLS: nor does one that names the Mac's key and holds another")
  check(!connects(PeerTransport.Key(oldSecret: hex(mac.key)), to: [PeerTransport.Key(scanned)]), "TLS: the pairing's key used the old way doesn't get through")

  // More than one Mac: the iPhone listens with every pairing it holds.
  let both = [PeerTransport.Key(scanned), PeerTransport.Key(scannedSecond)]
  check(connects(macKey, to: both) && connects(PeerTransport.Key(second), to: both), "TLS: an iPhone with two pairings takes either Mac")
  check(!connects(PeerTransport.Key(stranger), to: both), "TLS: and still no other")

  // An iPhone on the build from before pairing, and a Mac that was set up then.
  let old = PeerTransport.Key(oldSecret: "00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff")
  check(connects(old, to: [old]), "TLS: the old secret still gets through to an iPhone that holds it")
  check(!connects(macKey, to: [old]), "TLS: a pairing doesn't get through to an iPhone from before pairing")
  check(!connects(old, to: [PeerTransport.Key(scanned)]), "TLS: and the old secret doesn't get through to a paired iPhone")
}

@main
enum Checks {
  static func main() {
    let arguments = CommandLine.arguments
    if arguments.count == 4, arguments[1] == "--pair" {
      // The Mac app's part of pairing: a new key, shown as a code and put in the key file.
      let pairing = PeerPairing.generate(name: Host.current().localizedName ?? "")
      do {
        try pairing.code.write(toFile: arguments[2], atomically: true, encoding: .utf8)
        try (pairing.code + "\n").write(toFile: arguments[3], atomically: true, encoding: .utf8)
      } catch {
        print("can't write the pairing: \(error.localizedDescription)")
        exit(1)
      }
      // The ID is not a secret: it is what TLS sends in the clear.
      print(pairing.id)
      return
    }
    if arguments.count == 4, arguments[1] == "--read-picture" {
      // The system's barcode reader, which is also what the iPhone app's scanner is built on.
      let request = VNDetectBarcodesRequest()
      request.symbologies = [.qr]
      try? VNImageRequestHandler(url: URL(fileURLWithPath: arguments[2])).perform([request])
      let read = (request.results ?? []).compactMap(\.payloadStringValue)
      let shown = ((try? String(contentsOfFile: arguments[3], encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
      check(read.count == 1, "the picture of the pairing sheet holds one QR code (\(read.count))")
      check(read.first == shown && !shown.isEmpty, "which says what the Mac app says it shows")
      let pairing = read.first.flatMap { try? PeerPairing(code: $0) }
      check(pairing != nil && pairing?.code == shown, "and reads back as a pairing with that key")
      print(failures == 0 ? "pairing sheet: ok (the code on the Mac's screen reads back as the pairing, key \(pairing?.id ?? "?"))" : "pairing sheet: \(failures) of \(checks) failed")
      exit(failures == 0 ? 0 : 1)
    }
    if arguments.count == 3, arguments[1] == "--keys" {
      let read = PeerTransport.keys(inFile: (try? String(contentsOfFile: arguments[2], encoding: .utf8)) ?? "")
      print((read.keys.map(\.label) + (read.unreadable > 0 ? ["unreadable:\(read.unreadable)"] : [])).joined(separator: " "))
      return
    }
    keysAndIDs()
    codesRoundTrip()
    codesAreRefused()
    keyFiles()
    whichKeyForWhichPhone()
    handshakes()
    print(failures == 0 ? "pairing: ok (\(checks) checks)" : "pairing: \(failures) of \(checks) failed")
    exit(failures == 0 ? 0 : 1)
  }
}

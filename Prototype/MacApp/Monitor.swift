import AppKit
import CoreImage.CIFilterBuiltins
import CoreWLAN
import Darwin
import SwiftUI

// Nothering Link: the menu bar app for the iPhone link, and the whole Mac side in one bundle.
//
// The helper that does the work (the link tool, sing-box and the switching scripts) sits in
// Resources/helper. Set Up copies it to /usr/local/libexec/nothering-tun as root and starts it.
// Pair iPhone… makes the key the Mac and the iPhone share, hands it to the helper, and shows it
// as a code for the iPhone to scan. Those two steps need a password; the app carries no key.
// After that the app only reads what the helper and the link write (their state and pid files),
// and its settings are small files that the helper and the link follow, in a folder Set Up makes
// that only this user (and root) can write to.

// MARK: - Settings

enum Via: String, CaseIterable {
  case auto, cable, wireless

  var title: String {
    switch self {
    case .auto: "Auto"
    case .cable: "Cable"
    case .wireless: "Wireless"
    }
  }
}

enum Settings {
  /// Where the settings live, as the installed helper reads them: the folder install.sh makes
  /// (from 2.0.3), or /Users/Shared for a helper from before it, until Update Helper….
  static var folder: String {
    let own = "/Library/Application Support/Nothering Link"
    return exists(own) ? own : "/Users/Shared"
  }
  static var offFile: String { folder + "/nothering-tun.auto-off" }
  static var viaFile: String { folder + "/nothering-link.via" }
  static var noStandbyFile: String { folder + "/nothering-link.standby-off" }
  static var preferFile: String { folder + "/nothering-tun.prefer-phone" }
  static var quicFile: String { folder + "/nothering-tun.no-quic" }
  static let agentLabel = "local.nothering-link.monitor"
  static var agentFile: String { NSHomeDirectory() + "/Library/LaunchAgents/\(agentLabel).plist" }

  /// Opens at login unless that was turned off, and keeps the login item pointing at wherever the
  /// app is now. Called once at launch.
  static func settleLoginItem() {
    let defaults = UserDefaults.standard
    if !defaults.bool(forKey: "didFirstRun") {
      defaults.set(true, forKey: "didFirstRun")
      launchesAtLogin = true
    } else if launchesAtLogin {
      launchesAtLogin = true // rewrites the path
    }
  }

  private static func exists(_ path: String) -> Bool { FileManager.default.fileExists(atPath: path) }
  private static func setFlag(_ path: String, _ on: Bool) {
    if on {
      FileManager.default.createFile(atPath: path, contents: nil)
    } else {
      try? FileManager.default.removeItem(atPath: path)
    }
  }

  /// Whether the Mac may use the iPhone at all.
  static var isOn: Bool {
    get { !exists(offFile) }
    set { setFlag(offFile, !newValue) }
  }

  static var via: Via {
    get {
      let word = (try? String(contentsOfFile: viaFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      return Via(rawValue: word) ?? .auto
    }
    set {
      if newValue == .auto {
        try? FileManager.default.removeItem(atPath: viaFile)
      } else {
        try? newValue.rawValue.write(toFile: viaFile, atomically: true, encoding: .utf8)
      }
    }
  }

  /// Whether the link keeps the iPhone in sight while the Mac is on Wi-Fi or Ethernet.
  static var staysReady: Bool {
    get { !exists(noStandbyFile) }
    set { setFlag(noStandbyFile, !newValue) }
  }

  /// Whether the iPhone is used even while the Mac has Wi-Fi or Ethernet of its own.
  static var prefersPhone: Bool {
    get { exists(preferFile) }
    set { setFlag(preferFile, newValue) }
  }

  /// Whether QUIC is refused, so the web goes over TCP, which the iPhone carries better.
  static var refusesQUIC: Bool {
    get { exists(quicFile) }
    set { setFlag(quicFile, newValue) }
  }

  /// Opening at login is a launch agent, so it needs no approval and shows in Login Items.
  static var launchesAtLogin: Bool {
    get { exists(agentFile) }
    set {
      guard newValue else {
        try? FileManager.default.removeItem(atPath: agentFile)
        return
      }
      let plist: [String: Any] = [
        "Label": agentLabel,
        "ProgramArguments": [Bundle.main.executablePath ?? "/Applications/Nothering Link.app/Contents/MacOS/NotheringLink"],
        "RunAtLoad": true,
      ]
      try? FileManager.default.createDirectory(atPath: (agentFile as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
      (plist as NSDictionary).write(toFile: agentFile, atomically: true)
    }
  }
}

// MARK: - Helper setup

enum Helper {
  static let installed = "/usr/local/libexec/nothering-tun"
  static var bundled: String { (Bundle.main.resourcePath ?? "") + "/helper" }

  enum Setup: Equatable {
    case current
    case missing
    /// The app carries a different helper than the one installed.
    case outdated
  }

  private static func version(in folder: String) -> String? {
    (try? String(contentsOfFile: folder + "/VERSION", encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static var setup: Setup {
    guard let have = version(in: installed) else { return .missing }
    guard let want = version(in: bundled) else { return .current } // an app without a payload can't update anything
    return have == want ? .current : .outdated
  }

  /// Whether the helper has a key: the Mac has been paired, or was set up before pairing with the
  /// secret from then. The file is the helper's alone; that it is there is all the app can see.
  static var hasKey: Bool {
    FileManager.default.fileExists(atPath: installed + "/p2p-secret")
  }

  /// Runs one of the bundled scripts as root, asking for an administrator password, and waits for
  /// it. Returns what the script printed, or nil if the password prompt was cancelled.
  /// `argument` is handed to the script, and shows in the process list like any argument.
  @discardableResult
  static func runAsRoot(_ script: String, argument: String? = nil, prompt: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    process.arguments = [
      "-e", "on run argv",
      // Through bash, not executed directly: on a Mac the app was just carried to, the script is quarantined.
      "-e", "set command to \"/bin/bash \" & (quoted form of (item 1 of argv))",
      "-e", "if (count of argv) > 2 then set command to command & \" \" & (quoted form of (item 3 of argv))",
      "-e", "do shell script command with prompt (item 2 of argv) with administrator privileges",
      "-e", "end run",
      bundled + "/" + script, prompt,
    ] + (argument.map { [$0] } ?? [])
    let output = Pipe()
    process.standardOutput = output
    process.standardError = Pipe()
    do { try process.run() } catch { return nil }
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func install() -> String? {
    // This user is the one whose settings the helper follows.
    runAsRoot("install.sh", argument: NSUserName(), prompt: "Nothering Link wants to set up its helper, which switches the Mac to the iPhone when there's no network.")
  }

  static func uninstall() -> String? {
    runAsRoot("uninstall.sh", prompt: "Nothering Link wants to remove its helper, and with it the pairing with the iPhone.")
  }

  /// Makes a new pairing and gives its key to the helper. Nil if the password prompt was
  /// cancelled or the helper didn't take it; the Mac's keys are then as they were.
  ///
  /// The key must not be an argument (the process list shows those) and is never printed. It
  /// goes through a file only this user can read, in the user's own temporary folder, whose
  /// path is the argument; the file is gone again before this returns.
  static func pair() -> PeerPairing? {
    let pairing = PeerPairing.generate(name: Host.current().localizedName ?? "")
    let path = FileManager.default.temporaryDirectory.appendingPathComponent("nothering-pairing-\(UUID().uuidString)").path
    let file = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard file >= 0 else { return nil }
    defer { unlink(path) }
    let line = Array((pairing.code + "\n").utf8)
    let written = write(file, line, line.count)
    close(file)
    guard written == line.count else { return nil }
    let result = runAsRoot("pair.sh", argument: path, prompt: "Nothering Link wants to save a new pairing key for its helper. The iPhone then scans the code that appears.")
    return result == "paired" ? pairing : nil
  }
}

// MARK: - Pairing code

enum PairingCode {
  /// The pairing's code as a QR code, `side` points across.
  static func image(for code: String, side: CGFloat) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(code.utf8)
    // Read off a screen at arm's length: a quarter of the code may be lost and it still reads.
    filter.correctionLevel = "Q"
    guard let output = filter.outputImage else { return nil }
    // Whole pixels per module, so the edges stay sharp.
    let pixels = side * 2
    let scale = max(1, (pixels / output.extent.width).rounded(.down))
    let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
    guard let image = CIContext().createCGImage(scaled, from: scaled.extent) else { return nil }
    return NSImage(cgImage: image, size: NSSize(width: side, height: side))
  }
}

/// What Pair iPhone… shows once the helper has the key: the code, for the iPhone to scan.
struct PairingSheet: View {
  let pairing: PeerPairing
  let close: () -> Void

  var body: some View {
    VStack(spacing: 14) {
      Text("Scan this with the iPhone")
        .font(.title3.bold())
      Text("Open Nothering P2P on the iPhone, choose Pair with a Mac, and point the camera here.")
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      if let image = PairingCode.image(for: pairing.code, side: 260) {
        Image(nsImage: image)
          .interpolation(.none)
          .resizable()
          .frame(width: 260, height: 260)
          .padding(14)
          .background(.white, in: .rect(cornerRadius: 12))
          .accessibilityLabel("Pairing code")
      }
      Text("This code is the key: whoever scans it can use this Mac's link to your iPhone, so don't share a picture of it. It isn't shown again. If the iPhone didn't get it, choose Pair iPhone… once more.")
        .font(.caption)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      HStack {
        Text("Key \(pairing.id)")
          .font(.caption.monospaced())
          .foregroundStyle(.tertiary)
        Spacer()
        Button("Done", action: close)
          .keyboardShortcut(.defaultAction)
      }
    }
    .padding(20)
    .frame(width: 340)
  }
}

/// The window the code is shown in. The key lives in it and nowhere else in the app: closing
/// the window lets go of it.
@MainActor
final class PairingWindow: NSObject, NSWindowDelegate {
  static let shared = PairingWindow()
  private var window: NSWindow?

  func show(_ pairing: PeerPairing) {
    window?.close()
    let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: false)
    window.title = "Pair iPhone"
    window.isReleasedWhenClosed = false
    window.delegate = self
    window.contentView = NSHostingView(rootView: PairingSheet(pairing: pairing) { [weak window] in window?.close() })
    window.setContentSize(window.contentView?.fittingSize ?? NSSize(width: 340, height: 480))
    window.center()
    // Over whatever is in front: the user just typed a password for this.
    window.level = .floating
    self.window = window
    NSApp.activate(ignoringOtherApps: true)
    window.makeKeyAndOrderFront(nil)
  }

  func windowWillClose(_ notification: Notification) {
    window?.contentView = nil
    window = nil
  }
}

// MARK: - State

struct LinkState: Equatable {
  var fresh = false
  /// Listed, and the last word from it was an answer.
  var inSight = false
  /// The system lists an iPhone of this Mac's, which may be what it remembered from before a
  /// sleep, and how many connections to it in a row have come to nothing.
  var listed = false
  var unanswered = 0
  var carrier = ""
  var up: UInt64 = 0
  var down: UInt64 = 0
  /// Whether sessions share a few connections to the iPhone, and how many of those are open.
  var multiplexed = false
  var links = 0
  /// The key the iPhone last answered to: a pairing's ID, "old" for the secret from before
  /// pairing, or nothing while it hasn't answered.
  var key = ""
  /// iPhones in sight that are paired, and not with this Mac.
  var strangers = 0

  /// Listed, and connections to it come to nothing: its app has most likely stopped.
  var isSilent: Bool { listed && !inSight && unanswered > 0 }
  /// Listed and not heard from yet: the link is asking it.
  var isBeingAsked: Bool { listed && !inSight && unanswered == 0 }
}

enum Status: Equatable {
  case off
  case helperDown
  /// The helper is set up and has no key: no iPhone has been paired.
  case unpaired
  case using(carrier: String)
  /// On Wi-Fi or Ethernet, iPhone in range: it takes over if the network drops.
  case ready
  /// On Wi-Fi or Ethernet, iPhone not in range, or not being looked for.
  case standingBy
  /// No network, iPhone in range: the interface is coming up.
  case connecting
  /// No network, looking for the iPhone.
  case searching
  /// No network, and the iPhone hasn't turned up for a while.
  case notFound
  /// No network, and the iPhone is listed but doesn't answer: its app has most likely stopped.
  case notAnswering

  /// The dot always means the same thing: how the link to the iPhone is doing.
  /// Green: reachable. Yellow: working on it. Red: needed and not there. None: not needed, or off.
  var dot: NSColor? {
    switch self {
    case .using, .ready: .systemGreen
    case .connecting, .searching: .systemYellow
    case .notFound, .notAnswering, .helperDown, .unpaired: .systemRed
    case .off, .standingBy: nil
    }
  }

  /// The icon is solid only while the Mac's traffic goes through the iPhone.
  var isUsingPhone: Bool {
    if case .using = self { return true }
    return false
  }

  /// What the helper and the link report, as a status, once the helper is set up, paired and
  /// switched on. `onNetwork`: the Mac has Wi-Fi or Ethernet of its own.
  static func of(link: LinkState, tunnelOn: Bool, onNetwork: Bool, prefersPhone: Bool, staysReady: Bool) -> Status {
    if tunnelOn { return .using(carrier: link.carrier) }
    if onNetwork, prefersPhone {
      // The iPhone is wanted in place of the network: the helper turns it on once it answers.
      guard link.fresh else { return .helperDown }
      return link.inSight ? .connecting : .standingBy
    }
    if onNetwork {
      guard staysReady else { return .standingBy }
      guard link.fresh else { return .helperDown }
      return link.inSight ? .ready : .standingBy
    }
    guard link.fresh else { return .helperDown }
    if link.inSight || link.isBeingAsked { return .connecting }
    // Saying "looking" for as long as the system hands out a listing that doesn't answer
    // would leave the one thing that helps unsaid.
    return link.isSilent ? .notAnswering : .searching
  }
}

@MainActor
final class Monitor: ObservableObject {
  static let stateFile = "/var/run/nothering-link.json"
  static let pidFile = "/var/run/nothering-tun.pid"
  static let logFile = "/var/log/nothering-tun.log"

  @Published var status = Status.standingBy
  @Published var link = LinkState()
  @Published var network: String?
  @Published var wifiIsOn = true
  @Published var rateUp: Double = 0
  @Published var rateDown: Double = 0
  @Published var setup = Helper.setup
  @Published var isSettingUp = false
  @Published var isPairing = false

  @Published var isOn = Settings.isOn { didSet { if isOn != Settings.isOn { Settings.isOn = isOn; refresh() } } }
  @Published var via = Settings.via { didSet { if via != Settings.via { Settings.via = via } } }
  @Published var staysReady = Settings.staysReady { didSet { if staysReady != Settings.staysReady { Settings.staysReady = staysReady; refresh() } } }
  @Published var prefersPhone = Settings.prefersPhone { didSet { if prefersPhone != Settings.prefersPhone { Settings.prefersPhone = prefersPhone; refresh() } } }
  @Published var refusesQUIC = Settings.refusesQUIC { didSet { if refusesQUIC != Settings.refusesQUIC { Settings.refusesQUIC = refusesQUIC } } }
  @Published var launchesAtLogin = Settings.launchesAtLogin { didSet { if launchesAtLogin != Settings.launchesAtLogin { Settings.launchesAtLogin = launchesAtLogin } } }

  private var timer: Timer?
  private var previous: (up: UInt64, down: UInt64, at: Date)?
  private var searchingSince: Date?

  init() {
    refresh()
  }

  /// Looks again every second while the iPhone carries the Mac (the speed is shown), and every
  /// 4 seconds otherwise, when nothing shown changes often: a settings change refreshes at once.
  private func schedule() {
    let interval: TimeInterval = status.isUsingPhone ? 1 : 4
    guard timer?.timeInterval != interval else { return }
    timer?.invalidate()
    let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refresh() }
    }
    timer.tolerance = interval / 4
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }

  /// Installs, updates or removes the helper. The password prompt and the script run off the main thread.
  func runHelper(remove: Bool = false) {
    guard !isSettingUp else { return }
    isSettingUp = true
    Task.detached {
      _ = remove ? Helper.uninstall() : Helper.install()
      await MainActor.run {
        self.isSettingUp = false
        self.refresh()
      }
    }
  }

  /// Makes a new pairing, hands its key to the helper (which asks for a password), and shows
  /// the code for the iPhone to scan.
  func pair() {
    // Only with this app's own helper: one from before pairing would misread the key file.
    guard !isPairing, !isSettingUp, setup == .current else { return }
    isPairing = true
    Task.detached {
      let pairing = Helper.pair()
      await MainActor.run {
        self.isPairing = false
        self.refresh()
        if let pairing { PairingWindow.shared.show(pairing) }
      }
    }
  }

  func refresh() {
    let setup = Helper.setup
    if self.setup != setup { self.setup = setup }
    // Settings can also change from the command line.
    if isOn != Settings.isOn { isOn = Settings.isOn }
    if via != Settings.via { via = Settings.via }
    if staysReady != Settings.staysReady { staysReady = Settings.staysReady }
    if prefersPhone != Settings.prefersPhone { prefersPhone = Settings.prefersPhone }
    if refusesQUIC != Settings.refusesQUIC { refusesQUIC = Settings.refusesQUIC }

    let link = Self.readLink(at: Self.stateFile)
    let tunnelOn = Self.tunnelRunning()
    let wifi = CWWiFiClient.shared().interface()
    let network = Self.realNetwork(wifi: wifi?.interfaceName)
    let wifiIsOn = wifi?.powerOn() ?? false

    var status: Status
    if setup == .missing {
      status = .helperDown
    } else if !Helper.hasKey {
      status = .unpaired
    } else if !isOn {
      status = .off
    } else {
      status = .of(link: link, tunnelOn: tunnelOn, onNetwork: network != nil, prefersPhone: prefersPhone, staysReady: staysReady)
    }
    // Trying turns into "not found" once it has gone on longer than a cold find takes
    // (not while the Mac has a network to fall back on: nothing is missing then).
    if network == nil, status == .searching || status == .connecting {
      let since = searchingSince ?? Date()
      searchingSince = since
      if Date().timeIntervalSince(since) > 60 { status = .notFound }
    } else {
      searchingSince = nil
    }

    let now = Date()
    var rateUp = 0.0, rateDown = 0.0
    if let previous, link.fresh, link.up >= previous.up, link.down >= previous.down {
      let seconds = max(now.timeIntervalSince(previous.at), 0.2)
      rateUp = Double(link.up - previous.up) / seconds
      rateDown = Double(link.down - previous.down) / seconds
    }
    previous = link.fresh ? (link.up, link.down, now) : nil

    // Published only when changed: every change redraws the menu bar icon and the panel.
    if self.status != status { self.status = status }
    if self.network != network { self.network = network }
    if self.wifiIsOn != wifiIsOn { self.wifiIsOn = wifiIsOn }
    if self.link != link { self.link = link }
    if self.rateUp != rateUp { self.rateUp = rateUp }
    if self.rateDown != rateDown { self.rateDown = rateDown }
    schedule()
  }

  // MARK: Words

  var subtitle: String {
    Self.subtitle(status, link: link, isSetUp: setup != .missing, staysReady: staysReady, prefersPhone: prefersPhone)
  }

  var hint: String? {
    Self.hint(status, link: link, isSetUp: setup != .missing, cableOnly: via == .cable, wifiIsOn: wifiIsOn)
  }

  static func subtitle(_ status: Status, link: LinkState, isSetUp: Bool, staysReady: Bool, prefersPhone: Bool) -> String {
    switch status {
    case .off: return "Off"
    case .helperDown: return isSetUp ? "The helper isn't running" : "Not set up yet"
    case .unpaired: return "Not paired with an iPhone"
    case let .using(carrier):
      return "On via \(name(of: carrier)) · ↑ \(bytes(Double(link.up))) ↓ \(bytes(Double(link.down)))"
    case .ready: return "Ready · iPhone in range"
    case .standingBy:
      guard staysReady || prefersPhone else { return "Standing by" }
      if link.isSilent { return "Standing by · iPhone not answering" }
      return link.isBeingAsked ? "Standing by · checking on the iPhone" : "Standing by · iPhone not in range"
    case .connecting: return "Connecting to iPhone…"
    case .searching: return "Looking for iPhone…"
    case .notFound: return "iPhone not found"
    case .notAnswering: return "Open Nothering P2P on your iPhone"
    }
  }

  static func hint(_ status: Status, link: LinkState, isSetUp: Bool, cableOnly: Bool, wifiIsOn: Bool) -> String? {
    switch status {
    case .helperDown:
      return isSetUp ? "Set the helper up again to restart it." : "Set up the helper once to let this Mac use the iPhone."
    case .unpaired:
      return "Pair this Mac with the iPhone: it shows a code for Nothering P2P on the iPhone to scan."
    case .notAnswering:
      return "The iPhone doesn't answer: its app has most likely stopped. Open Nothering P2P on it, and keep the iPhone near the Mac or plug it in."
    case .searching, .notFound:
      if link.strangers > 0 { return "An iPhone in range isn't paired with this Mac. Pair it again, and scan the code on that iPhone." }
      if cableOnly { return "Plug in the iPhone and open Nothering P2P on it." }
      if !wifiIsOn { return "Turn Wi-Fi on to reach the iPhone without a cable, or plug it in." }
      if status == .notFound { return "Open Nothering P2P on the iPhone, or plug it in." }
      return nil
    default:
      // A Mac set up before pairing goes on with the secret from then until it is paired.
      if link.key == "old" { return "Still on the key from before pairing. Pair iPhone… makes this Mac a key of its own; scan it once the iPhone has the new app." }
      if status == .standingBy, link.isSilent { return "The iPhone doesn't answer: open Nothering P2P on it to have it ready when the network drops." }
      if !link.inSight, link.strangers > 0 { return "An iPhone in range isn't paired with this Mac." }
      return nil
    }
  }

  var phoneText: String {
    switch status {
    case .off: "Not in use"
    case let .using(carrier): "Connected, \(Self.name(of: carrier).lowercased())"
    case .ready, .connecting: "In range"
    case .standingBy: !staysReady ? "Not looking" : link.isSilent ? "Not answering" : link.isBeingAsked ? "Checking…" : "Not in range"
    case .searching: "Looking…"
    case .notFound: "Not found"
    case .notAnswering: "Not answering"
    case .helperDown: "Unknown"
    case .unpaired: "Not paired"
    }
  }

  var networkText: String {
    if status.isUsingPhone { return "iPhone's cellular" }
    return network ?? "None"
  }

  static func name(of carrier: String) -> String {
    switch carrier {
    case "cable": "Cable"
    case "wireless": "Wireless"
    default: "iPhone"
    }
  }

  // MARK: Reading the files

  static func readLink(at path: String) -> LinkState {
    guard let data = FileManager.default.contents(atPath: path),
          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let updated = json["updated"] as? Double
    else { return LinkState() }
    var state = LinkState()
    // The link writes its state when it changes and every 10 seconds regardless; it also
    // restarts when a setting changes.
    state.fresh = Date().timeIntervalSince1970 - updated < 30
    state.inSight = state.fresh && (json["inSight"] as? Bool ?? false)
    // A link from before these were written says neither, and is taken as it was then.
    state.listed = state.fresh && (json["listed"] as? Bool ?? false)
    state.unanswered = json["unanswered"] as? Int ?? 0
    state.carrier = json["carrier"] as? String ?? ""
    state.up = (json["up"] as? NSNumber)?.uint64Value ?? 0
    state.down = (json["down"] as? NSNumber)?.uint64Value ?? 0
    state.multiplexed = json["multiplexed"] as? Bool ?? false
    state.links = json["links"] as? Int ?? 0
    state.key = json["key"] as? String ?? ""
    state.strangers = json["strangers"] as? Int ?? 0
    return state
  }

  private static func tunnelRunning() -> Bool {
    guard let text = try? String(contentsOfFile: pidFile, encoding: .utf8),
          let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines))
    else { return false }
    // It runs as root, so asking about it is refused rather than answered: that still means it's there.
    return kill(pid, 0) == 0 || errno == EPERM
  }

  /// The Wi-Fi or Ethernet interface with a real address, by the helper's own test.
  private static func realNetwork(wifi: String?) -> String? {
    var interfaces: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&interfaces) == 0, let first = interfaces else { return nil }
    defer { freeifaddrs(interfaces) }
    var found: String?
    for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
      guard let address = entry.pointee.ifa_addr, address.pointee.sa_family == UInt8(AF_INET) else { continue }
      let name = String(cString: entry.pointee.ifa_name)
      guard name.hasPrefix("en") else { continue }
      let ip = address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
      guard ip >> 16 != 0xA9FE else { continue } // 169.254.x.x is no network
      if name == wifi { return "Wi-Fi" }
      found = "Ethernet"
    }
    return found
  }
}

func bytes(_ count: Double) -> String {
  let formatter = ByteCountFormatter()
  formatter.countStyle = .file
  formatter.allowsNonnumericFormatting = false // "0 KB", not "Zero KB"
  return formatter.string(fromByteCount: Int64(count))
}

// MARK: - Menu bar icon

enum MenuBarIcon {
  /// Nothering's own glyph, solid while the iPhone carries the Mac's traffic and dimmed otherwise,
  /// with the status dot at its corner. A template image can't hold a colored dot, so the glyph is
  /// tinted with the menu bar's text color at draw time, which follows light and dark menu bars.
  static func image(for status: Status) -> NSImage {
    let base = glyph(solid: status.isUsingPhone)
    guard let dot = status.dot else {
      base.isTemplate = true
      return base
    }
    return composed(base, dot: dot)
  }

  static func glyph(solid: Bool) -> NSImage {
    NSImage(named: solid ? "MenuBarIcon" : "MenuBarIconOff") ?? NSImage(systemSymbolName: "link", accessibilityDescription: nil)!
  }

  static func composed(_ base: NSImage, dot: NSColor?) -> NSImage {
    let image = NSImage(size: base.size, flipped: false) { rect in
      guard let context = NSGraphicsContext.current else { return false }
      // A layer of its own, so tinting and the gap below touch the glyph and not what's behind it.
      context.cgContext.beginTransparencyLayer(in: rect, auxiliaryInfo: nil)
      base.draw(in: rect)
      NSColor.labelColor.set()
      rect.fill(using: .sourceAtop)
      if let dot {
        let size: CGFloat = 6.5
        let spot = NSRect(x: rect.maxX - size, y: rect.minY, width: size, height: size)
        // A gap around the dot, so it reads against the glyph.
        context.compositingOperation = .clear
        NSBezierPath(ovalIn: spot.insetBy(dx: -1.25, dy: -1.25)).fill()
        context.compositingOperation = .sourceOver
        dot.set()
        NSBezierPath(ovalIn: spot).fill()
      }
      context.cgContext.endTransparencyLayer()
      return true
    }
    image.isTemplate = false
    return image
  }
}

/// `NotheringLink --render-states FILE.png` draws every menu bar state on a dark and a light
/// menu bar, to check the icons without having to get the Mac into each state.
enum StateSheet {
  static let states: [(Status, String)] = [
    (.using(carrier: "wireless"), "Using the iPhone (wireless or cable)"),
    (.ready, "On Wi-Fi, iPhone in range and ready"),
    (.standingBy, "On Wi-Fi, iPhone not in range"),
    (.connecting, "No network: looking for or connecting to the iPhone"),
    (.notFound, "No network and no iPhone, the iPhone's app not answering, or the helper isn't running"),
    (.off, "Switched off"),
  ]

  static func write(to path: String) {
    let row: CGFloat = 34, width: CGFloat = 470, height = row * CGFloat(states.count) + 16
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(width * 2), pixelsHigh: Int(height * 2), bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: width, height: height)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor(white: 0.13, alpha: 1).setFill()
    NSRect(x: 0, y: 0, width: width, height: height).fill()
    for (index, (status, label)) in states.enumerated() {
      let y = height - 8 - row * CGFloat(index + 1)
      for (column, appearance) in [NSAppearance.Name.darkAqua, .aqua].enumerated() {
        let tile = NSRect(x: 10 + CGFloat(column) * 44, y: y + 4, width: 38, height: 26)
        (column == 0 ? NSColor(white: 0.22, alpha: 1) : NSColor(white: 0.93, alpha: 1)).setFill()
        NSBezierPath(roundedRect: tile, xRadius: 6, yRadius: 6).fill()
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
          let icon = MenuBarIcon.composed(MenuBarIcon.glyph(solid: status.isUsingPhone), dot: status.dot)
          icon.draw(in: NSRect(x: tile.midX - 9, y: tile.midY - 9, width: 18, height: 18))
        }
      }
      (label as NSString).draw(at: NSPoint(x: 108, y: y + 9), withAttributes: [
        .font: NSFont.systemFont(ofSize: 13), .foregroundColor: NSColor(white: 0.92, alpha: 1),
      ])
    }
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
  }
}

// MARK: - Panel

struct Dot: View {
  let color: NSColor?

  var body: some View {
    Circle()
      .fill(color.map { Color(nsColor: $0) } ?? Color.secondary.opacity(0.35))
      .frame(width: 8, height: 8)
  }
}

struct Panel: View {
  @ObservedObject var monitor: Monitor

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      header
      Divider()
      details
      Divider()
      settings
      Divider()
      footer
    }
    .padding(14)
    .frame(width: 300)
  }

  private var header: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("Nothering Link").font(.headline)
          HStack(spacing: 5) {
            Dot(color: monitor.status.dot)
            Text(monitor.subtitle)
              .font(.subheadline)
              .monospacedDigit()
              .foregroundStyle(isError ? .red : .secondary)
              .lineLimit(2)
          }
        }
        Spacer()
        Toggle("Nothering Link", isOn: $monitor.isOn)
          .toggleStyle(.switch)
          .labelsHidden()
      }
      if let hint = monitor.hint {
        Text(hint)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if monitor.isSettingUp || monitor.isPairing {
        HStack(spacing: 6) {
          ProgressView().controlSize(.small)
          Text("Waiting for your password…").font(.caption).foregroundStyle(.secondary)
        }
      } else if monitor.setup != .current || monitor.status == .helperDown {
        Button(setupTitle) { monitor.runHelper() }
          .controlSize(.small)
      } else if monitor.status == .unpaired || monitor.link.key == "old" {
        Button("Pair iPhone…") { monitor.pair() }
          .controlSize(.small)
      }
      if monitor.setup == .outdated, !monitor.isSettingUp {
        Text("This app carries a newer helper than the one installed.")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var setupTitle: String {
    switch monitor.setup {
    case .missing: "Set Up…"
    case .outdated: "Update Helper…"
    case .current: "Set Up Again…"
    }
  }

  private var isError: Bool {
    monitor.status == .notFound || monitor.status == .notAnswering || monitor.status == .helperDown || monitor.status == .unpaired
  }

  private var details: some View {
    VStack(alignment: .leading, spacing: 6) {
      row("iPhone", monitor.phoneText)
      row("Mac's internet", monitor.networkText)
      if monitor.status.isUsingPhone {
        row("Speed", "↓ \(bytes(monitor.rateDown))/s  ↑ \(bytes(monitor.rateUp))/s")
        row("Connections", monitor.link.multiplexed ? "Shared (\(monitor.link.links) open)" : "One for each")
      }
    }
  }

  private func row(_ title: String, _ value: String) -> some View {
    HStack {
      Text(title)
      Spacer()
      Text(value)
        .monospacedDigit()
        .foregroundStyle(.secondary)
    }
  }

  private var settings: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text("Connect iPhone via")
        Spacer()
        Picker("Connect iPhone via", selection: $monitor.via) {
          ForEach(Via.allCases, id: \.self) { Text($0.title) }
        }
        .pickerStyle(.menu)
        .labelsHidden()
        .fixedSize()
      }
      Toggle("Keep iPhone ready while on Wi-Fi", isOn: $monitor.staysReady)
        .help("The Mac keeps the iPhone in sight, so it takes over within seconds when Wi-Fi drops. Without this, finding it can take up to 40 seconds.")
        .disabled(monitor.prefersPhone)
      Toggle("Use iPhone even on Wi-Fi", isOn: $monitor.prefersPhone)
        .help("For a Wi-Fi network that's slow or has no internet: the Mac goes through the iPhone whenever it answers, and back to the network when it doesn't.")
      Toggle("Web over TCP only (refuse QUIC)", isOn: $monitor.refusesQUIC)
        .help("Browsers fall back from HTTP/3 to TCP connections, which the iPhone opens itself. A site the browser remembers as HTTP/3 can take some seconds the first time. Changing this restarts the connection through the iPhone.")
      Toggle("Launch at login", isOn: $monitor.launchesAtLogin)
    }
    .toggleStyle(.checkbox)
  }

  private var footer: some View {
    HStack {
      Text("Built on Nothering")
        .font(.subheadline)
        .foregroundStyle(.secondary)
      Spacer()
      Menu {
        Text("Nothering Link \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")")
        Divider()
        Button("Show Log") { NSWorkspace.shared.open(URL(fileURLWithPath: Monitor.logFile)) }
        if monitor.setup == .current {
          // Also for a Mac that is paired already: with a new iPhone, or to replace a key.
          Button("Pair iPhone…") { monitor.pair() }
        }
        if monitor.setup != .missing {
          Button("Remove Helper…") { monitor.runHelper(remove: true) }
        }
        Link("Nothering on GitHub", destination: URL(string: "https://github.com/devxoul/nothering")!)
        Divider()
        Button("Quit Nothering Link") { NSApplication.shared.terminate(nil) }
          .keyboardShortcut("q")
      } label: {
        Image(systemName: "ellipsis")
      }
      .menuStyle(.borderlessButton)
      .menuIndicator(.hidden)
      .foregroundStyle(.secondary)
      .fixedSize()
    }
  }
}

@main
enum Main {
  /// Besides running as the menu bar app:
  ///   --install, --uninstall     set up or remove the helper (asks for a password), then exit
  ///   --render-states FILE.png   draw every menu bar state, to check the icons
  ///   --describe STATE.json none|wifi
  ///                              print what the panel would say (its line, then its hint) for
  ///                              a state file of the link's, with no network or on Wi-Fi: to
  ///                              check the words without getting the Mac into that state
  ///   --render-pairing FILE.png  draw what Pair iPhone… shows, for a pairing made up on the
  ///                              spot and installed nowhere, and print its code: to check that
  ///                              the code on the screen reads back as the pairing
  static func main() {
    let arguments = CommandLine.arguments
    if let index = arguments.firstIndex(of: "--render-states"), arguments.count > index + 1 {
      StateSheet.write(to: arguments[index + 1])
      return
    }
    if let index = arguments.firstIndex(of: "--describe"), arguments.count > index + 2 {
      let link = Monitor.readLink(at: arguments[index + 1])
      let status = Status.of(link: link, tunnelOn: false, onNetwork: arguments[index + 2] != "none", prefersPhone: false, staysReady: true)
      print(Monitor.subtitle(status, link: link, isSetUp: true, staysReady: true, prefersPhone: false))
      print(Monitor.hint(status, link: link, isSetUp: true, cableOnly: false, wifiIsOn: true) ?? "")
      return
    }
    if let index = arguments.firstIndex(of: "--render-pairing"), arguments.count > index + 1 {
      let pairing = PeerPairing.generate(name: Host.current().localizedName ?? "")
      let drawn = MainActor.assumeIsolated { () -> Bool in
        let renderer = ImageRenderer(content: PairingSheet(pairing: pairing) {}.background(Color(nsColor: .windowBackgroundColor)))
        renderer.scale = 2
        guard let image = renderer.cgImage else { return false }
        let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        return (try? png?.write(to: URL(fileURLWithPath: arguments[index + 1]))) != nil
      }
      print(drawn ? pairing.code : "the pairing sheet couldn't be drawn")
      exit(drawn ? 0 : 1)
    }
    if arguments.contains("--install") || arguments.contains("--uninstall") {
      let result = arguments.contains("--install") ? Helper.install() : Helper.uninstall()
      print(result ?? "cancelled, or it failed")
      exit(result == nil ? 1 : 0)
    }
    // One icon in the menu bar, however it was started (at login, or opened by hand).
    let me = ProcessInfo.processInfo.processIdentifier
    let twins = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
    if twins.contains(where: { $0.processIdentifier != me }) { return }
    Settings.settleLoginItem()
    NotheringLinkApp.main()
  }
}

struct NotheringLinkApp: App {
  @StateObject private var monitor = Monitor()

  var body: some Scene {
    MenuBarExtra {
      Panel(monitor: monitor)
    } label: {
      Image(nsImage: MenuBarIcon.image(for: monitor.status))
        .accessibilityLabel("Nothering Link")
    }
    .menuBarExtraStyle(.window)
  }
}

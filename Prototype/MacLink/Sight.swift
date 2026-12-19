import Foundation

/// Whether the iPhone counts as in sight.
///
/// What the system lists is not proof that the iPhone is there. After a sleep it hands back what
/// it knew before: on Dec 19 that was the iPhone's listener as it had been before the Mac slept,
/// on a port that was gone. The link said "iPhone in sight" and dialled it six times in 65
/// seconds, each ending in "No network route", until the system let the record go and a new
/// one connected at once.
///
/// So a listing alone says nothing. The iPhone counts as in sight once it has answered, and
/// stops counting when the Mac has slept, or when connections to it come to nothing. Until it
/// answers again it is only listed, and the link asks it on its own account (a connection
/// nobody is waiting for): at once when it is listed afresh, and otherwise now and then. When
/// connections keep coming to nothing, the link also starts looking for the iPhone from
/// scratch, so that it goes by what is found now and not by what it was told before.
///
/// Nothing here touches the network: the link tells it what happened, and asks it what to do.
struct Sight {
  /// Connections in a row that have to come to nothing before an iPhone that had answered is
  /// doubted, and before it is first looked for afresh.
  static let patience = 2
  /// A listing that appears this soon after the looking began is what the system remembered,
  /// handed over again, not something found afresh.
  static let replay: TimeInterval = 3
  /// How long a doubt may stand unasked while nobody is at the Mac. The Mac wakes by itself
  /// for a few seconds at a time while it sleeps, and those wakes are let pass.
  static let unattended: TimeInterval = 20

  /// The system lists an iPhone of this Mac's.
  private(set) var isListed = false
  /// Nothing says the iPhone is there: it hasn't answered yet, or not since the Mac slept, or
  /// connections to it have come to nothing.
  private(set) var isDoubted = true
  /// How many connections in a row came to nothing since the iPhone last answered.
  private(set) var unanswered = 0

  private var lookingSince: Date
  private var doubtedSince: Date
  /// When the link last asked on its own account, and how often since the doubt began.
  private var asked: Date?
  private var asks = 0
  /// The count of `unanswered` at which the iPhone is next looked for afresh, and how many
  /// more it takes the time after.
  private var afreshAt = Sight.patience
  private var afreshGap = 6

  init(at now: Date = Date()) {
    lookingSince = now
    doubtedSince = now
  }

  /// In sight: listed, and the last word from it was an answer.
  var isInSight: Bool { isListed && !isDoubted }

  /// The system's list changed. A listing that turns up afresh while the iPhone is in doubt is
  /// asked at once (see `askIsDue`).
  mutating func listed(_ listed: Bool, at now: Date = Date()) {
    let appeared = listed && !isListed
    isListed = listed
    guard appeared, isDoubted, now.timeIntervalSince(lookingSince) >= Self.replay else { return }
    // Not while it was asked a moment ago: a listing that comes and goes every few seconds
    // would have it asked without a pause.
    if let asked, now.timeIntervalSince(asked) < 5 { return }
    asked = nil
  }

  /// The Mac was asleep for long enough to have lost the iPhone: what is listed is from before.
  mutating func woke(at now: Date = Date()) {
    isDoubted = true
    doubtedSince = now
    unanswered = 0
    startOver()
  }

  /// The iPhone answered a connection, or sent something on one.
  mutating func answered() {
    isDoubted = false
    unanswered = 0
    startOver()
  }

  /// A connection to the iPhone came to nothing. Says whether it is time to look for the iPhone
  /// afresh: after `patience` in a row, and then ever more rarely. If starting over made the
  /// system forget later what it knows, doing it often would keep a record alive that it was
  /// about to let go by itself.
  mutating func missed(at now: Date = Date()) -> Bool {
    unanswered += 1
    if unanswered >= Self.patience, !isDoubted {
      isDoubted = true
      doubtedSince = now
    }
    guard unanswered >= afreshAt else { return false }
    afreshAt = unanswered + afreshGap
    afreshGap = min(afreshGap * 2, 24)
    return true
  }

  /// The link started looking from scratch: nothing is listed until the system says so again.
  mutating func lookingBegan(at now: Date = Date()) {
    lookingSince = now
    isListed = false
  }

  /// Whether the link should ask the iPhone now, on its own account: it is listed and in doubt,
  /// and wasn't asked lately. The first time at once, then after 30 seconds, a minute, and
  /// every two minutes from there.
  ///
  /// With nobody at the Mac (`attended` false: one of its short wakes with the screen dark) it
  /// waits, unless the doubt has stood for `unattended` seconds.
  func askIsDue(at now: Date = Date(), attended: Bool = true) -> Bool {
    guard isListed, isDoubted else { return false }
    guard attended || now.timeIntervalSince(doubtedSince) >= Self.unattended else { return false }
    guard let asked else { return true }
    let pause: TimeInterval = asks <= 1 ? 30 : asks == 2 ? 60 : 120
    return now.timeIntervalSince(asked) >= pause
  }

  /// The link asked, or found a connection already coming up that will tell as much.
  mutating func didAsk(at now: Date = Date()) {
    asked = now
    asks += 1
  }

  private mutating func startOver() {
    asked = nil
    asks = 0
    afreshAt = Self.patience
    afreshGap = 6
  }
}

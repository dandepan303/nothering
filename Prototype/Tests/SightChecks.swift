import Foundation

// Checks for Sight, run by Tests/run.sh: when the iPhone counts as in sight, when the link asks
// it on its own account, and when it starts looking for it afresh. Nothing here is on the
// network or takes any time: the clock is whatever each step says it is.

var failures = 0
var checks = 0
func check(_ condition: Bool, _ what: String) {
  checks += 1
  if !condition {
    failures += 1
    print("FAILED: \(what)")
  }
}

let start = Date(timeIntervalSince1970: 1_800_000_000)
func at(_ seconds: TimeInterval) -> Date { start.addingTimeInterval(seconds) }

/// A listing alone is no sighting: the iPhone has to answer.
func aListingIsNotASighting() {
  var sight = Sight(at: start)
  check(!sight.isInSight && !sight.isListed, "nothing is in sight before anything is listed")
  check(!sight.askIsDue(at: at(1)), "and there is nothing to ask")

  sight.listed(true, at: at(1))
  check(sight.isListed && !sight.isInSight, "an iPhone that is listed and hasn't answered isn't in sight")
  check(sight.askIsDue(at: at(1)), "it is asked at once")
  sight.didAsk(at: at(1))
  check(!sight.askIsDue(at: at(2)), "and not again while the answer is awaited")

  sight.answered()
  check(sight.isInSight, "once it answers it is in sight")
  check(!sight.askIsDue(at: at(100)), "an iPhone that answered isn't asked again")

  sight.listed(false, at: at(200))
  check(!sight.isInSight, "it is out of sight when it is no longer listed")
  sight.listed(true, at: at(202))
  check(sight.isInSight, "and back when it is listed again: nothing has put it in doubt")
}

/// Dec 19: the Mac wakes, and the system lists the iPhone as it was before the sleep.
func afterAWakeTheListingIsFromBefore() {
  var sight = Sight(at: start)
  sight.listed(true, at: at(1))
  sight.answered()
  check(sight.isInSight, "in sight before the sleep")

  sight.woke(at: at(500))
  check(sight.isListed && !sight.isInSight, "after the wake it is listed still, and not in sight")
  check(sight.askIsDue(at: at(500)), "it is asked at once")
  sight.didAsk(at: at(500))

  check(!sight.missed(at: at(510)), "one connection that comes to nothing isn't yet a reason to look afresh")
  check(sight.unanswered == 1 && !sight.isInSight, "it is counted, for the menu bar to say the iPhone doesn't answer")
  check(sight.missed(at: at(523)), "the second is: the link looks for the iPhone afresh")
  sight.lookingBegan(at: at(523))
  check(!sight.isListed, "nothing is listed until the system says so again")

  // The system hands the same listing over again, a moment later.
  sight.listed(true, at: at(523.2))
  check(sight.isListed && !sight.isInSight, "what it hands over at once is what it remembered: not in sight")
  check(!sight.askIsDue(at: at(524)), "and not asked on the spot: it was asked 24 seconds ago, and didn't answer")
  check(sight.askIsDue(at: at(531)), "it is asked again half a minute after the first time")
  sight.didAsk(at: at(531))
  check(!sight.askIsDue(at: at(580)) && sight.askIsDue(at: at(591)), "then after a minute")
  sight.didAsk(at: at(591))
  check(!sight.askIsDue(at: at(700)) && sight.askIsDue(at: at(711)), "and every two minutes from there")

  // The system lets the old record go, and the iPhone turns up as it is now.
  sight.listed(false, at: at(640))
  sight.listed(true, at: at(641))
  check(sight.askIsDue(at: at(641)), "an iPhone that is listed afresh is asked at once, whatever was asked before")
  sight.didAsk(at: at(641))
  sight.answered()
  check(sight.isInSight && sight.unanswered == 0, "it answers: in sight, with nothing held against it")
}

/// Connections that keep coming to nothing put an iPhone that had answered in doubt.
func connectionsThatComeToNothing() {
  var sight = Sight(at: start)
  sight.listed(true, at: at(1))
  sight.answered()

  check(!sight.missed(at: at(10)) && sight.isInSight, "one miss is let pass: still in sight")
  sight.answered()
  check(sight.unanswered == 0, "an answer clears it")
  _ = sight.missed(at: at(20))
  check(sight.missed(at: at(30)), "two in a row: the link looks afresh")
  check(!sight.isInSight && sight.isListed, "and the iPhone isn't in sight any more, listed as it is")

  // How often it looks afresh while nothing answers: after 2 misses, then 6 more, 12 more, 24
  // more, and every 24 from there. A miss takes 10 seconds and more.
  var again: [Int] = [2]
  for miss in 3...80 where sight.missed(at: at(Double(miss) * 13)) {
    again.append(miss)
  }
  check(again == [2, 8, 20, 44, 68], "it looks afresh ever more rarely while nothing answers (\(again))")

  sight.answered()
  _ = sight.missed(at: at(2000))
  check(sight.missed(at: at(2013)), "after an answer the count starts over")
}

/// A listing that comes and goes doesn't have the iPhone asked without a pause.
func aListingThatComesAndGoes() {
  var sight = Sight(at: start)
  sight.listed(true, at: at(10))
  sight.didAsk(at: at(10))
  sight.listed(false, at: at(12))
  sight.listed(true, at: at(13))
  check(!sight.askIsDue(at: at(13)), "listed again 3 seconds after it was asked: not asked again yet")
  sight.listed(false, at: at(20))
  sight.listed(true, at: at(21))
  check(sight.askIsDue(at: at(21)), "listed again later: asked at once")
}

/// The Mac's short wakes with the screen dark are let pass.
func nobodyAtTheMac() {
  var sight = Sight(at: start)
  sight.listed(true, at: at(1))
  sight.answered()
  sight.woke(at: at(900))
  check(!sight.askIsDue(at: at(901), attended: false), "in a wake with the screen dark the iPhone isn't asked")
  check(!sight.askIsDue(at: at(911), attended: false), "nor ten seconds into it")
  check(sight.askIsDue(at: at(921), attended: false), "one that lasts 20 seconds is taken for someone being there")
  sight.woke(at: at(1800))
  check(!sight.askIsDue(at: at(1805), attended: false), "the next dark wake starts the count again")
  check(sight.askIsDue(at: at(1805), attended: true), "and with someone at the Mac it is asked at once")
}

@main
enum Checks {
  static func main() {
    aListingIsNotASighting()
    afterAWakeTheListingIsFromBefore()
    connectionsThatComeToNothing()
    aListingThatComesAndGoes()
    nobodyAtTheMac()
    print(failures == 0 ? "sight: ok (\(checks) checks)" : "sight: \(failures) of \(checks) failed")
    exit(failures == 0 ? 0 : 1)
  }
}

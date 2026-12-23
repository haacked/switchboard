import Foundation

@testable import SwitchboardCore

public let utc = TimeZone(identifier: "UTC")!

public let losAngeles = TimeZone(identifier: "America/Los_Angeles")!

public let kolkata = TimeZone(identifier: "Asia/Kolkata")!

/// Years away from the real clock, so a test catches code that reads the clock in place of `now`.
public let fixedNow = epochMs(2030, 6, 15, 12, 0, zone: utc)

public let farFuture = epochMs(2090, 1, 1, zone: utc)

public let pr1204 = Wait.PullRequest(number: 1204)

public let flagCache = Wait.SessionTarget(id: "k3x9p", name: "flag-cache")

public func epochMs(
  _ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0, _ second: Int = 0, zone: TimeZone
) -> Int64 {
  var calendar = Calendar(identifier: .gregorian)
  calendar.timeZone = zone
  let parts = DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second)
  return Int64(calendar.date(from: parts)!.timeIntervalSince1970 * 1000)
}

public func waitOn(
  _ kind: Wait.Kind, pr: Wait.PullRequest? = nil, session: Wait.SessionTarget? = nil, state: AttentionState? = nil,
  who: String? = nil, environment: String? = nil, service: String? = nil, until: Int64? = nil, note: String? = nil,
  then: Wait.Then = .resume
) -> Wait {
  Wait(
    id: "w1", kind: kind, pr: pr, session: session, state: state, who: who, environment: environment, service: service,
    until: until, note: note, created: 0, then: then)
}

public func withWaits(_ waits: [Wait]?, done: Bool = false) -> Session {
  var s = session(done: done)
  s.waits = waits
  return s
}

public func resolved(_ wait: Wait, _ outcome: String, _ t: Int64) throws -> Event {
  event("wait-resolved", t, ["wait": try JSON(encoding: wait), "outcome": .string(outcome)])
}

public struct NoSuchSession: Error {}

public func findFlagCache(_ text: String) throws -> Wait.SessionTarget {
  guard ["k3x9p", "k3", "flag-cache"].contains(text) else { throw NoSuchSession() }
  return flagCache
}

public func buildWait(_ request: WaitRequest, waiter: String = "s1", now: Int64 = fixedNow) throws -> Wait {
  try request.makeWait(id: "w7", waiter: waiter, now: now, findSession: findFlagCache)
}

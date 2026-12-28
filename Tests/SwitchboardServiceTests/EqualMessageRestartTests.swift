import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// Two messages with the same text stay apart after a restart of sbd, because each delivery event names the `sent`
/// event of its message (#1135).
@Suite(.timeLimit(.minutes(1))) struct EqualMessageRestartTests {
  static let text = "My decisions"

  static func sent(_ extra: [String: JSON] = [:]) -> (String, JSON) {
    let data: [String: JSON] = ["text": .string(text), "delivery": .string(Delivery.queued.rawValue), "by": "you"]
    return ("sent", .object(data.merging(extra) { $1 }))
  }

  static let submitted: (String, JSON) = (
    "decisions_submitted", ["message": .string(text), "ref": "summary:1", "delivery": "queued"]
  )

  /// Loads a new service on a log that holds a launch and then `later`, and returns the ids of the `later` events.
  private func restart(_ b: SaveBench, _ later: [(String, JSON)]) throws -> (Service, [Int64]) {
    try b.add(b.work())
    let ids = try ([("started", ["trigger": "send"])] + later).enumerated().map { i, event in
      try b.service.store.append(
        Event(session: "s1", t: nowMs() - 60_000 + Int64(i), kind: event.0, data: event.1)
      ).id
    }
    let service = try Service(home: b.home, sbPath: "/usr/bin/true")
    try onLargeStack { try service.load() }
    service.queue.sync {}
    service.showLivePane("s1")
    return (service, Array(ids.dropFirst()))
  }

  private func events(_ service: Service, _ kinds: String...) throws -> [Event] {
    try service.queue.sync { try service.store.events(session: "s1", kinds: kinds) }
  }

  /// Starts the paste of the first queued message, as `paste` does, and returns its `pasting` event.
  private func startNext(_ service: Service) throws -> Event {
    let started = service.queue.sync { () -> Bool in
      guard let message = service.entries["s1"]?.pending.removeFirst() else { return false }
      return service.startPaste("s1", message) != nil
    }
    try #require(started)
    return try #require(try events(service, "pasting").last)
  }

  private func delivery(_ service: Service) -> DecisionsDelivery? {
    service.queue.sync { service.entries["s1"]?.facts.decisionsDelivery }
  }

  /// The plain message is ahead of the submit, so the first outcome is the plain message's.
  @Test(arguments: [("delivered", .delivered), ("delivery_unknown", .unknown)] as [(String, DecisionsDelivery)])
  func anOutcomeAfterARestartIsTheOneOfItsOwnMessage(_ outcome: String, _ end: DecisionsDelivery) throws {
    let b = try SaveBench()
    // The bench deletes its home when it goes away.
    defer { withExtendedLifetime(b) {} }
    let (service, ids) = try restart(b, [Self.sent(), Self.sent(), Self.submitted])
    try #require(delivery(service) == .sending)

    for (id, expected) in [(ids[0], .sending), (ids[1], end)] as [(Int64, DecisionsDelivery)] {
      let pasting = try startNext(service)
      #expect(pasting.data["sent"]?.int == Int(id))
      service.queue.sync {
        _ = service.record("s1", outcome, ["text": .string(Self.text), "sent": pasting.data["sent"] ?? .null])
      }
      #expect(delivery(service) == expected)
    }
  }

  /// sbd stopped during the paste of the plain message, which is ahead of the submit.
  @Test func anUnknownPasteBeforeARestartNamesItsOwnMessage() throws {
    let pasting: (String, JSON) = ("pasting", ["text": .string(Self.text), "sent": 2])
    let b = try SaveBench()
    // The bench deletes its home when it goes away.
    defer { withExtendedLifetime(b) {} }
    let (service, ids) = try restart(b, [Self.sent(), Self.sent(), Self.submitted, pasting])
    try #require(ids[0] == 2)

    #expect(try events(service, "delivery_unknown").map { $0.data["sent"]?.int } == [Int(ids[0])])
    #expect(delivery(service) == .sending)
    #expect(try startNext(service).data["sent"]?.int == Int(ids[1]))
  }

  /// tmux failed the paste of the second message, so that message goes back to the front of the queue.
  @Test func aFailedPasteNamesItsOwnMessage() throws {
    let b = try SaveBench()
    defer { withExtendedLifetime(b) {} }
    let (service, ids) = try restart(b, [Self.sent(), Self.sent()])

    service.queue.sync {
      guard let message = service.entries["s1"]?.pending.removeLast(), service.startPaste("s1", message) != nil else {
        return
      }
      service.noteFailedPaste("s1", message)
    }

    #expect(try events(service, "requeued").map { $0.data["sent"]?.int } == [Int(ids[1])])
    let log = try service.queue.sync { try service.store.events(session: "s1") }
    #expect(SessionReplay.replaying(log, session: b.work()).pending.map(\.sent) == [ids[1], ids[0]])
  }

  @Test func aRestoredMessageKeepsTheDetailsOfItsSend() throws {
    let b = try SaveBench()
    defer { withExtendedLifetime(b) {} }
    let (service, _) = try restart(b, [Self.sent(["runHere": true]), Self.sent()])

    #expect(service.queue.sync { service.entries["s1"]?.pending.map(\.runHere) } == [true, false])
  }
}

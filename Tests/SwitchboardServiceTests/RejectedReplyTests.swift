import Foundation
import Testing

@testable import SwitchboardCore
@testable import SwitchboardService

/// A Stop that the store rejected, as when the disk is full (#1202).
@Suite struct RejectedReplyTests {
  typealias Cards = AnsweredSummaryCardServiceTests

  static let reply = "Pushed.\n\nWant me to push the tag too?"

  /// Runs `body` with a session whose Stop the store rejected. `restore` makes the store take events again.
  static func withRejectedStop(_ body: (Service, _ restore: () throws -> Void) throws -> Void) throws {
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      service.queue.sync {
        _ = service.record("s1", "UserPromptSubmit", ["prompt": "go"])
        service.entries["s1"]?.session.atTurnEnd = Box(.pause(pauseOf(), requested: 1_000))
      }
      try home.blockWrites(to: "events")
      service.queue.sync { _ = service.record("s1", "Stop", ["last_assistant_message": .string(reply)]) }
      try #require(try service.shownItem("s1").ref == "stop:0")
      try body(service) { try home.unblockWrites(to: "events") }
    }
  }

  static func replayed(_ service: Service) throws -> SessionFacts {
    facts(try service.store.events(session: "s1"))
  }

  @Test func theNextEventStoresTheReplyBeforeItself() throws {
    try Self.withRejectedStop { service, restore in
      try restore()

      service.queue.sync { _ = service.record("s1", "note", [:]) }

      let stored = try service.store.events(session: "s1").map(\.kind)
      #expect(Array(stored.suffix(2)) == ["Stop", "note"])
      let ref = try service.shownItem("s1").ref
      #expect(ref != "stop:0")
      #expect(try Self.replayed(service).namesAnswerableItem(ref))
      #expect(try Self.replayed(service).lastReply == Self.reply)
    }
  }

  @Test func eachRejectedReplyIsStoredInItsOrder() throws {
    try Self.withRejectedStop { service, restore in
      let read = "Which tag?"
      service.queue.sync { _ = service.record("s1", "reconciled", ["lastReply": .string(read)]) }
      try restore()

      Self.storeReply(service)

      #expect(try service.store.events(session: "s1").suffix(2).map(\.kind) == ["Stop", "reconciled"])
      let ref = try service.shownItem("s1").ref
      #expect(ref != "stop:0")
      #expect(try Self.replayed(service).namesAnswerableItem(ref))
    }
  }

  /// Runs `before`, rejects the events that `rejected` records, and stores what sbd kept of them once the store takes
  /// events again. The facts must then name the reply as a replay of the log does.
  private static func factsAfterRejecting(
    before: (Service) -> Void = { _ in }, _ rejected: (Service) -> Void
  ) throws -> SessionFacts {
    try withResult { service, home in
      try service.addLive("s1", name: "s1")
      service.queue.sync { before(service) }
      try home.blockWrites(to: "events")
      service.queue.sync { rejected(service) }
      try home.unblockWrites(to: "events")
      storeReply(service)

      let live = try #require(service.queue.sync { service.entries["s1"]?.facts })
      let logged = try replayed(service)
      #expect(live.lastReplyEvent != 0)
      #expect(live.lastReplyEvent == logged.lastReplyEvent)
      #expect(live.lastStop == logged.lastStop)
      return live
    }
  }

  private static func withResult<T>(_ body: (Service, Home) throws -> T) throws -> T {
    var result: T?
    try withService(config: ["triage": ["enabled": false]]) { service, home in result = try body(service, home) }
    return try #require(result)
  }

  private static func read(_ service: Service, _ text: String) {
    _ = service.record("s1", "reconciled", ["lastReply": .string(text)])
  }

  /// A read that finds only newer activity records the reply that sbd already has.
  @Test(arguments: [true, false])
  func aRejectedReadThatRepeatsTheReplyDoesNotNameIt(byStop: Bool) throws {
    let facts = try Self.factsAfterRejecting { service in
      if byStop {
        _ = service.record("s1", "Stop", ["last_assistant_message": .string(Self.reply)])
      } else {
        Self.read(service, Self.reply)
      }
      Self.read(service, Self.reply)
    }

    #expect((facts.lastStop != 0) == byStop)
  }

  @Test(arguments: [true, false])
  func theRejectedTextOfABlankStopGetsASummaryKey(stopStored: Bool) throws {
    func stop(_ service: Service) { _ = service.record("s1", "Stop", ["last_assistant_message": "\n"]) }

    let facts = try Self.factsAfterRejecting(before: { if stopStored { stop($0) } }) { service in
      if !stopStored { stop(service) }
      Self.read(service, Self.reply)
    }

    #expect(facts.lastStop == facts.lastReplyEvent)
  }

  @Test func theRejectedReplyAfterAnImportWithoutOneGetsNoSummaryKey() throws {
    let facts = try Self.factsAfterRejecting(before: { _ = $0.record("s1", "imported", [:]) }) { service in
      Self.read(service, Self.reply)
    }

    #expect(facts.lastStop == 0)
  }

  /// The session records no other event, so only the tick can store its reply.
  @Test func theTickStoresTheReplyOfAnIdleSession() throws {
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      try refuseEvents("reconciled", home)
      service.queue.sync { Self.read(service, Self.reply) }
      try allowEvents(home)

      service.tick()

      #expect(try service.store.events(session: "s1").map(\.kind) == ["reconciled"])
    }
  }

  @Test func aHostsHookStoresTheReplyBeforeItself() throws {
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      try refuseEvents("reconciled", home)
      service.queue.sync { Self.read(service, Self.reply) }
      try allowEvents(home)

      let id = try #require(HostEventID("01700000000000000000-4242-abcd"))
      let recorded = try service.queue.sync {
        try service.hook(
          ["session": "s1", "payload": ["hook_event_name": "Notification", "message": "hi"]],
          stamp: HostEventStamp(id: id, site: .host("mini"), t: 1_000))
      }
      try #require(recorded != nil)

      #expect(try service.store.events(session: "s1").map(\.kind) == ["reconciled", "Notification"])
    }
  }

  @Test func anAnswerToTheOldRefIsRefusedAndOneToTheNewRefHoldsTheItem() throws {
    try Self.withRejectedStop { service, restore in
      let old = try service.shownItem("s1")
      try restore()

      let refused = try Cards.choose(service, old, option: "Yes")
      #expect(refused.error?.contains("new item since you looked") == true, "\(refused.error ?? "sent")")
      #expect(try Cards.sent(service).isEmpty)

      let item = try service.shownItem("s1")
      let sent = try Cards.choose(service, item, option: "Yes")
      #expect(sent.ok, "\(sent.error ?? "")")
      #expect(try service.shownItem("s1").answerHeld)
      #expect(try Cards.sent(service).map { $0.data["answers"]?.string } == [item.ref])
    }
  }

  private static func storeReply(_ service: Service) {
    service.queue.sync { service.storeUnstoredReplies("s1") }
  }

  /// A store that takes the next event and still rejects the reply must not hold up the session's later events.
  @Test func aReplyThatTheStoreRejectsBesideAStoredEventIsDropped() throws {
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      try refuseEvents("Stop", home)
      try service.queue.sync {
        _ = service.record("s1", "Stop", ["last_assistant_message": .string(Self.reply)])
        try service.recordStored("s1", "note")
      }
      try allowEvents(home)

      service.queue.sync { _ = service.record("s1", "note", [:]) }

      #expect(try service.store.events(session: "s1", kinds: ["Stop", "note"]).map(\.kind) == ["note", "note"])
    }
  }

  @Test func aStoreThatStillRejectsChangesNothing() throws {
    try Self.withRejectedStop { service, restore in
      Self.storeReply(service)
      #expect(try service.shownItem("s1").ref == "stop:0")

      try restore()
      for _ in 1...2 { Self.storeReply(service) }

      #expect(try service.store.events(session: "s1", kinds: ["Stop"]).count == 1)
      #expect(try service.shownItem("s1").ref != "stop:0")
    }
  }
}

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
      try #require(try service.shownItem("s1").ref.hasPrefix("stop:-"))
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
      #expect(!ref.hasPrefix("stop:-"))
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
      #expect(!ref.hasPrefix("stop:-"))
      #expect(try Self.replayed(service).namesAnswerableItem(ref))
    }
  }

  /// Runs `before`, rejects the events that `rejected` records, and stores what sbd kept of them once the store takes
  /// events again. The facts must then name the reply as a replay of the log does.
  private static func factsAfterRejecting(
    before: (Service) -> Void = { _ in }, _ rejected: (Service) -> Void
  ) throws -> SessionFacts {
    var result: SessionFacts?
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      service.queue.sync { before(service) }
      try home.blockWrites(to: "events")
      service.queue.sync { rejected(service) }
      try home.unblockWrites(to: "events")
      storeReply(service)

      let live = try #require(service.queue.sync { service.entries["s1"]?.facts })
      let logged = try replayed(service)
      #expect(live.lastReplyEvent > 0)
      #expect(live.lastReplyEvent == logged.lastReplyEvent)
      #expect(live.lastStop == logged.lastStop)
      #expect(live.lastAsk == logged.lastAsk)
      result = live
    }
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

  /// Each fact names the reply that set it, whatever replies came after it.
  @Test(arguments: ["\n", "Which tag?", "Done."])
  func theKeptAskNamesTheReplyThatAsked(_ next: String) throws {
    let facts = try Self.factsAfterRejecting { service in
      for text in [Self.reply, next] { _ = service.record("s1", "Stop", ["last_assistant_message": .string(text)]) }
    }

    #expect(facts.lastAsk?.stop == ["\n": facts.lastReplyEvent - 1, "Which tag?": facts.lastReplyEvent][next])
  }

  /// The store rejects the replies of one kind, and takes the rest once it recovers. A replay reads events by their ids,
  /// so a reply that is older than a stored event is lost.
  @Test(arguments: [
    ("Stop", ["reconciled", "note"]), ("reconciled", ["Stop", "note"]), ("none", ["Stop", "reconciled", "note"]),
  ])
  func theStoreKeepsEachReplyThatItTakes(_ rejected: String, _ stored: [String]) throws {
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      try home.blockWrites(to: "events")
      service.queue.sync {
        _ = service.record("s1", "Stop", ["last_assistant_message": .string(Self.reply)])
        Self.read(service, "Which tag?")
      }
      try home.unblockWrites(to: "events")
      try refuseEvents(rejected, home)

      service.queue.sync { _ = service.record("s1", "note", [:]) }

      #expect(try service.store.events(session: "s1").map(\.kind) == stored)
    }
  }

  /// The tick stores the later reply. The earlier one can't follow it into the log.
  @Test func aReplyOlderThanTheOneThatTheTickStoredIsDropped() throws {
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      try home.blockWrites(to: "events")
      service.queue.sync {
        _ = service.record("s1", "Stop", ["last_assistant_message": .string(Self.reply)])
        Self.read(service, "Which tag?")
      }
      try home.unblockWrites(to: "events")
      try refuseEvents("Stop", home)
      Self.storeReply(service)
      try allowEvents(home)

      Self.storeReply(service)

      #expect(try service.store.events(session: "s1").map(\.kind) == ["reconciled"])
    }
  }

  /// The store recovers after sbd checked the user's answer and before it records the message.
  @Test(arguments: [true, false])
  func anAnswerCheckedBeforeTheReplyWasStoredHoldsItsItem(anotherEventComesFirst: Bool) throws {
    try Self.withRejectedStop { service, restore in
      let old = try service.shownItem("s1").ref
      try restore()

      let sent = try service.queue.sync {
        if anotherEventComesFirst { try service.recordStored("s1", "note") }
        return try service.recordStored("s1", "sent", ["text": "Yes", "delivery": "queued", "answers": .string(old)])
      }

      let ref = try service.shownItem("s1").ref
      #expect(ref != old)
      #expect(sent.data["answers"]?.string == ref)
      #expect(try service.shownItem("s1").answerHeld)
    }
  }

  /// A tool call's own argument can look like a ref.
  @Test func aHookPayloadKeepsItsText() throws {
    try Self.withRejectedStop { service, restore in
      let old = try service.shownItem("s1").ref
      try restore()
      Self.storeReply(service)

      let call = service.queue.sync {
        service.record("s1", "PreToolUse", ["tool_name": "lookup", "tool_input": ["ref": .string(old)]])
      }

      #expect(call.data["tool_input"]?["ref"]?.string == old)
    }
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

      let recorded = try service.queue.sync {
        try service.hook(
          ["session": "s1", "payload": ["hook_event_name": "Notification", "message": "hi"]],
          stamp: PauseHookGateTests.stamp)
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

  /// Folding the Stop records `unhighlighted`. The store takes that event, so the Stop can't follow it.
  @Test func anEventThatTheRejectedReplyCausesComesAfterIt() throws {
    try withService(config: ["triage": ["enabled": false]]) { service, home in
      try service.addLive("s1", name: "s1")
      try refuseEvents("Stop", home)
      service.queue.sync {
        service.entries["s1"]?.session.done = true
        service.entries["s1"]?.session.highlighted = true
        _ = service.record("s1", "Stop", ["last_assistant_message": .string(Self.reply)])
      }
      try allowEvents(home)

      Self.storeReply(service)

      let kinds = try service.store.events(session: "s1").map(\.kind)
      #expect(kinds.contains("unhighlighted"))
      #expect(!kinds.contains("Stop"))
    }
  }

  @Test func aStoreThatStillRejectsChangesNothing() throws {
    try Self.withRejectedStop { service, restore in
      let lost = try service.shownItem("s1").ref
      Self.storeReply(service)
      #expect(try service.shownItem("s1").ref == lost)

      try restore()
      for _ in 1...2 { Self.storeReply(service) }

      #expect(try service.store.events(session: "s1", kinds: ["Stop"]).count == 1)
      #expect(!(try service.shownItem("s1").ref.hasPrefix("stop:-")))
    }
  }
}

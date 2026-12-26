import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A choice on the session's own summary card while the terminal shows no prompt box (#1084).
@Suite struct AnsweredSummaryCardServiceTests {
  static let card: JSON = [
    "summary": "It asks which way to go.",
    "options": [
      ["label": "Ship it", "action": "send", "message": "ship it"], ["label": "Tell it", "action": "reply"],
    ],
  ]

  /// Runs `body` with the item of a session's summary card. The session pauses when its turn ends, so sbd queues each
  /// message.
  static func withCard(_ body: (Service, TriageItem) throws -> Void) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      let set = service.handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card]))
      try #require(set.ok, "\(set.error ?? "")")
      service.queue.sync { service.entries["s1"]?.session.atTurnEnd = Box(.pause(pauseOf(), requested: 1_000)) }
      try body(service, try service.shownItem("s1"))
    }
  }

  static func choose(_ service: Service, _ item: TriageItem) -> Response {
    service.handleOnLargeStack(
      Request(op: "choose", args: ["session": "s1", "ref": .string(item.ref), "option": "1"]))
  }

  static func loseBox(_ service: Service) {
    service.queue.sync { _ = service.record("s1", SessionFacts.promptBoxEvent, ["shown": false]) }
  }

  static func sent(_ service: Service) throws -> [Event] { try service.store.events(session: "s1", kinds: ["sent"]) }

  @Test func aSecondChoiceOnAnAnsweredCardIsRefused() throws {
    try Self.withCard { service, item in
      let first = Self.choose(service, item)
      try #require(first.ok, "\(first.error ?? "")")
      Self.loseBox(service)

      let second = Self.choose(service, item)

      #expect(!second.ok)
      #expect(try Self.sent(service).map { $0.data["answers"]?.string } == [item.ref])
      #expect(try service.shownItem("s1").source == .rule)
    }
  }

  @Test func aMessageThatNamesNoItemLeavesTheCard() throws {
    try Self.withCard { service, item in
      let send = service.handleOnLargeStack(Request(op: "send", args: ["session": "s1", "text": "hello"]))
      try #require(send.ok, "\(send.error ?? "")")
      Self.loseBox(service)

      #expect(try Self.sent(service).map { $0.data["answers"] } == [nil])
      #expect(try service.shownItem("s1").ref == item.ref)
    }
  }
}

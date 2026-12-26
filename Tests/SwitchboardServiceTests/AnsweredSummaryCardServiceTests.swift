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
      ["label": "Compact it", "action": "send", "message": "/compact"],
    ],
  ]

  /// Runs `body` with the item of a session's summary card. The session pauses when its turn ends, so sbd queues each
  /// message.
  static func withCard(after events: [Event] = [], _ body: (Service, TriageItem) throws -> Void) throws {
    try withService { service, _ in
      try service.addLive("s1", name: "s1")
      service.queue.sync { for e in events { service.entries["s1"]?.facts.apply(e) } }
      let set = service.handleOnLargeStack(Request(op: "summary-set", args: ["session": "s1", "card": card]))
      try #require(set.ok, "\(set.error ?? "")")
      service.queue.sync { service.entries["s1"]?.session.atTurnEnd = Box(.pause(pauseOf(), requested: 1_000)) }
      try body(service, try service.shownItem("s1"))
    }
  }

  static func choose(
    _ service: Service, _ item: TriageItem, option: String = "Ship it", insideClaude: Bool = false
  ) -> Response {
    service.handleOnLargeStack(
      Request(
        op: "choose",
        args: [
          "session": "s1", "ref": .string(item.ref), "option": .string(option), "insideClaude": .bool(insideClaude),
        ]))
  }

  static func loseBox(_ service: Service) {
    service.queue.sync { _ = service.record("s1", SessionFacts.promptBoxEvent, ["shown": false]) }
  }

  static func sent(_ service: Service) throws -> [Event] { try service.store.events(session: "s1", kinds: ["sent"]) }

  /// An answer that a Claude Code chooses, such as the Manager's, counts too.
  @Test(arguments: [false, true])
  func aSecondChoiceOnAnAnsweredCardIsRefused(insideClaude: Bool) throws {
    try Self.withCard { service, item in
      let first = Self.choose(service, item, insideClaude: insideClaude)
      try #require(first.ok, "\(first.error ?? "")")
      Self.loseBox(service)

      let second = Self.choose(service, item)

      #expect(!second.ok)
      #expect(try Self.sent(service).map { $0.data["answers"]?.string } == [item.ref])
      #expect(try service.shownItem("s1").source == .rule)
    }
  }

  /// The Inbox field sends the ref of the item with every message.
  @Test(arguments: ["/compact", "/login"])
  func aTypedSlashCommandLeavesTheCard(_ command: String) throws {
    try Self.withCard { service, item in
      let send = service.handleOnLargeStack(
        Request(
          op: "send",
          args: ["session": "s1", "text": .string(command), "ref": .string(item.ref), "via": "inbox"]))
      try #require(send.ok, "\(send.error ?? "")")
      Self.loseBox(service)

      #expect(try Self.sent(service).map { $0.data["answers"] } == [nil])
      #expect(try service.shownItem("s1").ref == item.ref)
    }
  }

  @Test func anOptionThatSendsASlashCommandAnswersTheCard() throws {
    try Self.withCard { service, item in
      let choice = Self.choose(service, item, option: "Compact it")
      try #require(choice.ok, "\(choice.error ?? "")")
      Self.loseBox(service)

      #expect(try Self.sent(service).map { $0.data["answers"]?.string } == [item.ref])
      #expect(try service.shownItem("s1").source == .rule)
    }
  }

  /// The Board's merge button sends the ref of the item, whatever the card asks.
  @Test func aMessageThatAnswersAPRRuleLeavesTheCard() throws {
    let pr = PullRequest(
      id: "PR_42", number: 42, url: "https://github.com/acme/widgets/pull/42", repo: "acme/widgets", head: "feature",
      headSha: "abc123", mergeable: .conflicting)
    let events = [
      event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, 2, "Pushed."),
      event("pr", 3, ["pr": try JSON(encoding: pr), "comments": []]),
    ]
    try Self.withCard(after: events) { service, item in
      let merge = try #require(item.options.first { $0.byRule == true && $0.action == .send }?.message)
      let send = service.handleOnLargeStack(
        Request(op: "send", args: ["session": "s1", "text": .string(merge), "ref": .string(item.ref)]))
      try #require(send.ok, "\(send.error ?? "")")
      Self.loseBox(service)

      #expect(try Self.sent(service).map { $0.data["answers"] } == [nil])
      #expect(try service.shownItem("s1").ref == item.ref)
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

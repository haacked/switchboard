import Foundation
import SwitchboardCore
import Testing

@testable import SwitchboardService

/// A message to a session whose last reply gives its item, while sbd holds an answer to that item (#1131).
@Suite struct AnsweredReplyItemServiceTests {
  typealias Cards = AnsweredSummaryCardServiceTests

  /// Runs `body` with the item of an offer in the last reply, beside a conflict on the PR. The session pauses when its
  /// turn ends, so sbd queues each message.
  static func withOffer(_ body: (Service, TriageItem) throws -> Void) throws {
    try withService(config: ["triage": ["enabled": false]]) { service, _ in
      try service.addLive("s1", name: "s1")
      let events = [
        event("UserPromptSubmit", 1, ["prompt": "go"]), stop(2, 2, "Pushed.\n\nWant me to push the tag too?"),
        event("pr", 3, ["pr": try JSON(encoding: Cards.pr(.ruleOption)), "comments": []]),
      ]
      service.queue.sync {
        for e in events { service.entries["s1"]?.facts.apply(e) }
        service.entries["s1"]?.session.atTurnEnd = Box(.pause(pauseOf(), requested: 1_000))
      }
      let item = try service.shownItem("s1")
      try #require(item.source == .fallback && item.ref == "stop:2")
      try body(service, item)
    }
  }

  @Test(arguments: ["Yes", "No"])
  func aSecondChoiceWhileSbdHoldsTheFirstIsRefused(_ second: String) throws {
    try Self.withOffer { service, item in
      try #require(try Cards.choose(service, item, option: "Yes").ok)

      let response = try Cards.choose(service, try service.shownItem("s1"), option: second)

      #expect(!response.ok)
      #expect(response.error?.contains("already holds your answer") == true, "\(response.error ?? "sent")")
      #expect(try Cards.sent(service).map { $0.data["answers"]?.string } == [item.ref])
    }
  }

  @Test func aTypedMessageAndARulesOptionStillGo() throws {
    try Self.withOffer { service, item in
      try #require(try Cards.choose(service, item, option: "Yes").ok)

      let typed = Cards.send(service, "Tag it v2.", ["ref": .string(item.ref), "via": "inbox"])
      try #require(typed.ok, "\(typed.error ?? "")")
      let merge = try Cards.choose(service, try service.shownItem("s1"), option: "Merge main")
      try #require(merge.ok, "\(merge.error ?? "")")

      #expect(try Cards.sent(service).map { $0.data["answers"]?.string } == [item.ref, item.ref, nil])
    }
  }

  @Test(arguments: [("Tag it v2.", true), ("/compact", false)])
  func aTypedAnswerTurnsTheChoicesOffAndASlashCommandDoesNot(_ text: String, _ refused: Bool) throws {
    try Self.withOffer { service, item in
      try #require(Cards.send(service, text, ["ref": .string(item.ref), "via": "inbox"]).ok)

      let response = try Cards.choose(service, try service.shownItem("s1"), option: "Yes")

      #expect(response.ok == !refused, "\(response.error ?? "sent")")
      #expect((response.error?.contains("already holds your answer") == true) == refused)
    }
  }

  /// A job report's prompt takes the offer's item away, and the end of its turn puts the item back under the same ref.
  @Test(arguments: [("Tag it v2.", true), ("/compact", false)])
  func aTypedAnswerDuringAJobReportsTurnHoldsTheItemThatComesBack(_ text: String, _ refused: Bool) throws {
    try Self.withOffer { service, item in
      let report = "<task-notification>\n<status>completed</status>\n</task-notification>"
      service.queue.sync {
        service.entries["s1"]?.facts.apply(event("UserPromptSubmit", 10, ["prompt": .string(report)]))
      }
      try #require(Cards.send(service, text, ["ref": .string(item.ref), "via": "inbox"]).ok)
      service.queue.sync { service.entries["s1"]?.facts.apply(stop(11, 11, "The job finished.")) }
      let back = try service.shownItem("s1")
      try #require(back.ref == item.ref && back.answerHeld == refused, "\(back.ref) \(back.answerHeld)")

      let response = try Cards.choose(service, back, option: "No")

      #expect(response.ok == !refused, "\(response.error ?? "sent")")
      #expect((response.error?.contains("already holds your answer") == true) == refused)
      #expect(try Cards.sent(service).first?.data["answers"]?.string == (refused ? item.ref : nil))
    }
  }

  @Test func aSecondSetOfPicksOnAModelsSummaryIsRefused() throws {
    try Self.withOffer { service, item in
      let summary: JSON = [
        "stop": 2, "title": "Pick the fixes", "kind": "decision", "summary": "It asks which.", "multiSelect": true,
        "options": [
          ["label": "One", "action": "send", "message": "Fix one."],
          ["label": "Two", "action": "send", "message": "Fix two."],
        ],
      ]
      service.queue.sync { _ = service.record("s1", "triage", summary) }
      let shown = try service.shownItem("s1")
      try #require(shown.source == .summary && shown.multiSelect && shown.ref == item.ref)
      func pick(_ options: JSON) -> Response {
        service.handleOnLargeStack(
          Request(op: "choose", args: ["session": "s1", "ref": .string(shown.ref), "options": options]))
      }
      let first = pick(["1", "2"])
      try #require(first.ok, "\(first.error ?? "")")

      #expect(pick(["1"]).error?.contains("already holds your answer") == true)
      #expect(try Cards.sent(service).count == 1)
    }
  }
}

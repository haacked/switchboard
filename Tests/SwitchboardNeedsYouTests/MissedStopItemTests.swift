import Foundation
import Testing

@testable import SwitchboardCore

/// The item after a reply that no Stop brought, or that came without a prompt (#1202).
@Suite struct MissedStopItemTests {
  typealias Replies = HeldReplyAnswerTests

  static let card = Event(id: 3, session: "s1", t: 3, kind: Triage.sessionEvent, data: decisionSummaryJSON)
  static let withCard = [opPrompt(1, "go"), stop(2, 2, "I planned the storage."), card]

  static func item(_ events: [Event]) throws -> TriageItem {
    let f = facts(events)
    return try #require(Triage.item(f, Attention.evaluate(session(), f, now: 1000), kind: .work))
  }

  // MARK: The session's card

  @Test func aLaterTurnsReplyReplacesTheCard() throws {
    try #require(try Self.item(Self.withCard).ref == "summary:3")

    let item = try Self.item(Self.withCard + [Replies.read(20, Replies.offer, endedCard: 3)])

    #expect(item.ref == "stop:20")
    #expect(item.source == .fallback)
  }

  /// The card's own turn can write its reply after the card, and the event can name a card that a newer one replaced.
  @Test(arguments: [nil, 2, 0])
  func aReplyThatEndsNoCardOfTheSessionLeavesTheCard(_ ended: Int64?) throws {
    let item = try Self.item(Self.withCard + [Replies.read(20, Replies.offer, endedCard: ended)])

    #expect(item.ref == "summary:3")
  }

  // MARK: Asking about an older list

  static let laterReply: [Event] = [stop(20, 20, Replies.offer)]
  static let question = "About decision 2: why?"

  /// The user opened the list of the reply at Stop 2. The reply at Stop 20 then gave the item, and the user asked about
  /// the list.
  static func askedAboutOlderList() throws -> [Event] {
    let summarized =
      Replies.fallback
      + [event("triage", 3, try #require(decisionSummaryJSON.object).merging(["stop": 2]) { $1 })]
    let before = summarized + [decisionsOpened(4, t: 4, ref: "stop:2")] + laterReply
    let shown = try item(before)
    try #require(shown.ref == "stop:20" && shown.hasDecisionList)
    let ask = DecisionAsk(
      ref: "stop:2", number: 2, askId: "ask-1", text: "Why?", message: question,
      verdict: .init(state: .canContinue, reason: "offered"), item: shown)
    return before + [
      event("decision_asked", 21, try JSON(encoding: ask).object ?? [:]), opPrompt(22, question),
      stop(23, 23, "Because."),
    ]
  }

  static func shown(_ events: [Event]) -> (
    item: TriageItem?, decisions: DecisionList?, decisionsSent: Bool, claudeBlocked: Bool
  ) {
    let f = facts(events)
    return Triage.itemAndDecisions(f, Attention.evaluate(session(), f, now: 1000), kind: .work)
  }

  @Test func theItemKeepsItsOwnRefWhileTheAskHoldsIt() throws {
    let events = try Self.askedAboutOlderList()

    let shown = Self.shown(events)

    #expect(shown.item?.ref == "stop:20")
    #expect(shown.decisions?.ref == "stop:2")
    #expect(shown.decisions?.newer == [])
    #expect(facts(events).namesAnswerableItem("stop:20"))
  }

  @Test func anAnswerToTheHeldItemHoldsIt() throws {
    let events = try Self.askedAboutOlderList()
    let before = facts(events)
    let after = facts(events + [Replies.sent("stop:20")])

    let item = Triage.item(after, Attention.evaluate(session(), before, now: 1000), kind: .work)

    #expect(item?.answerHeld == true)
  }

  /// Resend needs the item of the decisions that the submit sent.
  @Test func aSubmitOfTheOlderListReadsAsSent() throws {
    let submit = event("decisions_submitted", 30, ["message": "My decisions", "ref": "stop:2"])

    let shown = Self.shown(try Self.askedAboutOlderList() + [submit])

    #expect(shown.decisionsSent)
    #expect(shown.decisions == nil)
  }

  // MARK: A blank Stop

  @Test(arguments: ["", " \n\t"])
  func aBlankStopGetsNoSummaryAndTheTextReadAfterItGetsOne(_ blank: String) throws {
    let stopped = facts([opPrompt(1, "go"), stop(2, 2, blank)])
    #expect(!Triage.mayNeedSummary(stopped))

    let f = facts([opPrompt(1, "go"), stop(2, 2, blank), Replies.read(5, Replies.offer)])

    #expect(f.lastStop == 5)
    #expect(Triage.mayNeedSummary(f))
  }

  // MARK: A rejected reply

  @Test func aStoredReplyNamesTheItemAsAReplayOfTheLogDoes() throws {
    let lost = event("Stop", 2, ["last_assistant_message": .string(proseQuestion)], id: 0)
    var f = facts([opPrompt(1, "go"), lost])
    let unstored = try #require(facts([opPrompt(1, "go")]).unstoredReply(lost, after: nil))
    try #require(f.replyItemRef == "stop:0")

    f.nameUnstoredReply(7, keysSummary: unstored.keysSummary)

    let replayed = facts([opPrompt(1, "go"), stop(7, 2, proseQuestion)])
    #expect(f.replyItemRef == "stop:7")
    #expect(f.lastStop == replayed.lastStop)
    #expect(f.lastAsk == replayed.lastAsk)
  }

  @Test func aReplyThatAPromptFollowedGetsNoSummaryKey() {
    let lost = event("Stop", 2, ["last_assistant_message": .string(proseQuestion)], id: 0)
    var f = facts([opPrompt(1, "go"), lost, opPrompt(3, "next")])

    f.nameUnstoredReply(7, keysSummary: true)

    #expect(f.replyItemRef == "stop:7")
    #expect(f.lastStop == 0)
  }
}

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

  // MARK: A turn whose prompt sbd missed

  /// The user acknowledged the card and answered a decision of it. A prompt ends both, and so does the reply of a turn
  /// whose prompt sbd missed.
  @Test(arguments: [
    (opPrompt(20, "next"), true), (Replies.read(20, Replies.offer, endedCard: 3), true),
    (Replies.read(20, Replies.offer, endedCard: 2), false), (Replies.read(20, Replies.offer), false),
  ])
  func aLaterTurnEndsTheAcknowledgmentAndTheOpenList(_ next: Event, _ ends: Bool) throws {
    let before = Self.withCard + [decisionsOpened(4, t: 4, ref: "summary:3")]
    let f = facts(before)
    let ack = Acknowledgment(
      Attention.evaluate(session(), f, now: 5), f, item: try Self.item(before))
    let acknowledged = before + [event("ack", 5, try JSON(encoding: ack).object ?? [:])]
    try #require(facts(acknowledged).acknowledgment != nil)

    let after = facts(acknowledged + [next])

    #expect((after.acknowledgment == nil) == ends)
    #expect(after.decisionList?.stale == ends)
  }

  /// The missed prompt can be the user's question about the list, whose answer the read brings. A question that sbd has
  /// not pasted is not that prompt.
  @Test(arguments: [
    ([], true), ([event("pasting", 6, ["text": .string(question)])], false),
    ([event("pasting", 6, ["text": .string(question)]), event("delivered", 7, ["text": .string(question)])], false),
    ([event("pasting", 6, ["text": .string(question)]), event("requeued", 7, ["text": .string(question)])], true),
    ([opPrompt(6, question)], false),
  ])
  func aPastedQuestionAboutTheListLeavesTheListOpen(_ paste: [Event], _ stale: Bool) throws {
    let before = [event("SessionStart", 0)] + Self.withCard + [decisionsOpened(4, t: 4, ref: "summary:3")]
    let ask = DecisionAsk(
      ref: "summary:3", number: 2, askId: "ask-1", text: "Why?", message: Self.question,
      verdict: .init(state: .needsYou, reason: "asked"), item: try Self.item(before))
    let asked = before + [event("decision_asked", 5, try JSON(encoding: ask).object ?? [:])] + paste
    try #require(facts(asked).clarifying != nil)

    let after = facts(asked + [Replies.read(20, Replies.offer, endedCard: 3)])

    #expect(after.decisionList?.stale == stale)
  }

  // MARK: A rejected reply

  @Test func aRenamedReplyKeepsTheRestOfTheFacts() throws {
    var f = facts([opPrompt(1, "go"), stop(-2, 2, proseQuestion), decisionsOpened(4, t: 4, ref: "stop:-2")])
    #expect(!Triage.mayNeedSummary(f), "a summary would name an id that the store never gives")

    f.renameReply(-9, to: 9)
    f.renameReply(-2, to: 7)

    let stored = facts([opPrompt(1, "go"), stop(7, 2, proseQuestion), decisionsOpened(4, t: 4, ref: "stop:7")])
    #expect(try JSON(encoding: f) == JSON(encoding: stored))
    #expect(Triage.mayNeedSummary(f))
  }

  @Test func anEventNamesARenamedReplyByItsNewRef() {
    let data: JSON = [
      "answers": "stop:-2", "ref": "stop:-3", "text": "stop:-2", "item": ["ref": "stop:-2"], "other": ["stop:-2"],
    ]

    #expect(
      Triage.renamingReplies([-2: 7], in: data) == [
        "answers": "stop:7", "ref": "stop:-3", "text": "stop:-2", "item": ["ref": "stop:7"], "other": ["stop:-2"],
      ])
  }
}

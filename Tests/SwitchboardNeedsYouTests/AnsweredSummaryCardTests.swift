import Foundation
import Testing

@testable import SwitchboardCore

/// The session's own summary card while sbd holds a message that finds no prompt box (#1084).
@Suite struct AnsweredSummaryCardTests {
  static let ref = "summary:22"

  static func answer(_ ref: String = ref) -> Event {
    event("sent", 50, ["text": "Fix it.", "delivery": "queued", "by": "you", "answers": .string(ref)])
  }

  static let otherMessage = event("sent", 50, ["text": "Report from s2.", "delivery": "queued", "by": "sbd"])

  static func submitted(ref: String = ref, delivery: String = "queued") -> Event {
    event("decisions_submitted", 60, ["message": "My decisions", "ref": .string(ref), "delivery": .string(delivery)])
  }

  static func card(decisions: Int = 0) -> TriageSummary {
    var card = BlockedWorkShape.draftedCard
    card.decisions = (0..<decisions).map {
      PendingDecision(number: $0 + 1, header: "D\($0 + 1)", question: "Which?", options: [.init(label: "A")])
    }
    return card
  }

  /// A finished turn that wrote `card`, then `events`.
  static func turn(_ events: [Event], card: TriageSummary = card()) throws -> SessionFacts {
    facts(
      [event("UserPromptSubmit", 0, ["prompt": "go"]), try summaryEvent(22, 1, card), stop(23, 2, "Opened #42.")]
        + events)
  }

  static let missing = promptBoxEvent(100, shown: false)

  func verdict(_ f: SessionFacts) -> Verdict { Attention.evaluate(session(), f, now: 1000) }

  func expectCardLeads(_ f: SessionFacts, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let item = try #require(Triage.item(f, verdict(f), kind: .work), sourceLocation: sourceLocation)
    #expect(item.source == .session, sourceLocation: sourceLocation)
    #expect(item.ref == Self.ref, sourceLocation: sourceLocation)
    #expect(!Triage.sessionDrafts(f, verdict(f)).isEmpty, sourceLocation: sourceLocation)
  }

  func expectMissingBoxLeads(_ f: SessionFacts, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let v = verdict(f)
    let item = try #require(Triage.item(f, v, kind: .work), sourceLocation: sourceLocation)
    #expect(item.source == .rule, sourceLocation: sourceLocation)
    #expect(item.title == Triage.ruleTitle(Attention.promptBoxMissingVerdict.reason), sourceLocation: sourceLocation)
    #expect(item.options.isEmpty, sourceLocation: sourceLocation)
    #expect(Triage.sessionDrafts(f, v).isEmpty, sourceLocation: sourceLocation)
    #expect(!DraftReplies.mayBeChecking(f, v), sourceLocation: sourceLocation)
  }

  /// A lone decision makes no list, so a message answers its card.
  @Test(arguments: [0, 1])
  func anAnsweredCardGivesWayToTheMissingBox(decisions: Int) throws {
    try expectMissingBoxLeads(try Self.turn([Self.answer(), Self.missing], card: Self.card(decisions: decisions)))
  }

  /// The message goes back to the queue when claude exits at a dialog. No prompt dropped the card.
  @Test(arguments: [BlockedClaude.trustExit, .codeModeRefusal, .loginFailure])
  func anAnsweredCardGivesWayToAnotherBlock(_ blocked: BlockedClaude) throws {
    // A failed login's own prompt would drop the card.
    let block = blocked == .loginFailure ? Array(blocked.events.dropFirst()) : blocked.events
    let f = try Self.turn([Self.answer()] + block)
    let v = verdict(f)
    try #require(v.claudeBlocked && f.sessionSummary != nil)

    let item = try #require(Triage.item(f, v, kind: .work))

    #expect(item.source == .rule)
    #expect(!item.options.contains { $0.action == .send })
  }

  /// The user can answer after sbd already said that the box is missing.
  @Test func anAnswerDuringTheMissingBoxRetiresTheCard() throws {
    try expectMissingBoxLeads(try Self.turn([Self.missing, Self.answer()]))
  }

  /// The user can still be typing in the card, so a message from someone else must not take it away.
  @Test func aCardThatNobodyAnsweredStillLeads() throws {
    try expectCardLeads(try Self.turn([Self.otherMessage, Self.missing]))
  }

  @Test func anAnswerToAnEarlierCardLeavesTheNewCard() throws {
    let f = try Self.turn([Self.answer("summary:9"), Self.missing])
    try expectCardLeads(f)
  }

  @Test func aNewCardStartsUnanswered() throws {
    let f = try Self.turn([Self.answer(), Self.missing, try summaryEvent(70, 110, Self.card())])
    #expect(Triage.item(f, verdict(f), kind: .work)?.ref == "summary:70")
  }

  @Test func theSameCardIsBackWithTheBox() throws {
    let before = try Self.turn([])
    let after = try Self.turn([Self.answer(), Self.missing, promptBoxEvent(200, shown: true)])

    #expect(Triage.item(after, verdict(after), kind: .work) == Triage.item(before, verdict(before), kind: .work))
  }

  // MARK: Decision lists

  /// The app keeps unsent text on a decision only while the item shows the list.
  @Test func aDecisionListThatIsNotSubmittedKeepsItsCard() throws {
    let f = try Self.turn([Self.answer(), Self.missing], card: Self.card(decisions: 2))

    try expectCardLeads(f)
    #expect(Triage.item(f, verdict(f), kind: .work)?.decisions.count == 2)
  }

  @Test func aSubmittedDecisionListGivesWay() throws {
    try expectMissingBoxLeads(try Self.turn([Self.submitted(), Self.missing], card: Self.card(decisions: 2)))
  }

  @Test func aSubmitOfAnEarlierListLeavesTheCard() throws {
    let submit = Self.submitted(ref: "summary:9")
    try expectCardLeads(try Self.turn([submit, Self.missing], card: Self.card(decisions: 2)))
  }

  /// Resend is on the card, and sbd refuses it once the item is another one.
  @Test func aSubmitWhoseDeliveryIsUnknownKeepsTheCard() throws {
    let unknown = event("delivery_unknown", 70, ["text": "My decisions"])
    let f = try Self.turn(
      [Self.submitted(delivery: "pasted"), unknown, Self.otherMessage, Self.missing], card: Self.card(decisions: 2))

    try #require(f.decisionsDelivery == .unknown)
    try expectCardLeads(f)
  }

  // MARK: Acknowledgment

  @Test func anAcknowledgmentOfTheMissingBoxDoesNotBringTheCardBack() throws {
    var f = try Self.turn([Self.answer(), Self.missing])
    let v = verdict(f)
    let ack = Acknowledgment(v, f, item: Triage.item(f, v, kind: .work))
    f.apply(event("ack", 300, try JSON(encoding: ack).object ?? [:]))

    let shown = Attention.shown(
      verdict(f), f, now: 1000, acknowledgedMs: RecheckSettings().acknowledgedMs, kind: .work)

    #expect(shown.state == .waiting)
    #expect(Triage.item(f, shown, kind: .work) == nil)
  }
}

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
  static func log(_ events: [Event], card: TriageSummary = card()) throws -> [Event] {
    [event("UserPromptSubmit", 0, ["prompt": "go"]), try summaryEvent(22, 1, card), stop(23, 2, "Opened #42.")]
      + events
  }

  static func turn(_ events: [Event], card: TriageSummary = card()) throws -> SessionFacts {
    facts(try log(events, card: card))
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
    #expect(item.decisions.isEmpty, sourceLocation: sourceLocation)
    let drafts = try cardDrafts(try Self.turn([]))
    #expect(item.drafts == drafts, sourceLocation: sourceLocation)
    #expect(Triage.sessionDrafts(f, v) == drafts, sourceLocation: sourceLocation)
    // sbd has not read the draft's GitHub comment.
    #expect(DraftReplies.mayBeChecking(f, v), sourceLocation: sourceLocation)
  }

  /// The drafts that the card's own item shows.
  func cardDrafts(_ f: SessionFacts) throws -> [InboxDraft] {
    let item = try #require(Triage.item(f, verdict(f), kind: .work))
    try #require(item.source == .session && !item.drafts.isEmpty)
    return item.drafts
  }

  /// A lone decision makes no list, so a message answers its card.
  @Test(arguments: [0, 1])
  func anAnsweredCardGivesWayToTheMissingBox(decisions: Int) throws {
    try expectMissingBoxLeads(try Self.turn([Self.answer(), Self.missing], card: Self.card(decisions: decisions)))
  }

  /// The message goes back to the queue when claude exits at a dialog. No prompt dropped the card.
  @Test(arguments: [BlockedClaude.trustExit, .codeModeRefusal, .loginFailure, .startupScreen, .startupExit])
  func anAnsweredCardGivesWayToAnotherBlock(_ blocked: BlockedClaude) throws {
    // A failed login's own prompt would drop the card.
    let block = blocked == .loginFailure ? Array(blocked.events.dropFirst()) : blocked.events
    let f = try Self.turn([Self.answer()] + block)
    let v = verdict(f)
    try #require(v.claudeBlocked && f.sessionSummary != nil)

    let item = try #require(Triage.item(f, v, kind: .work))

    #expect(item.source == .rule)
    #expect(!item.options.contains { $0.action == .send })
    #expect(item.drafts == (try cardDrafts(try Self.turn([]))))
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
    var expected = try #require(Triage.item(before, verdict(before), kind: .work))
    expected.answerHeld = true

    let after = try Self.turn([Self.answer(), Self.missing, promptBoxEvent(200, shown: true)])

    #expect(Triage.item(after, verdict(after), kind: .work) == expected)
  }

  // MARK: Drafts

  static func target(_ comment: Int64) -> ResolvedTarget {
    ResolvedTarget(
      target: ReplyTarget(repo: "acme/widgets", pr: 42, kind: .reviewComment, id: comment), root: comment,
      author: "ann", path: "a.swift", line: 3, excerpt: "Why?",
      url: "https://github.com/acme/widgets/pull/42#discussion_r\(comment)")
  }

  static let postedURL = "https://github.com/acme/widgets/pull/42#discussion_r5001"

  /// Draft 1 is posted, draft 2 is ready, and draft 3 names no comment. Then `events`.
  static func mixedDrafts(_ events: [Event]) throws -> SessionFacts {
    var card = card()
    card.drafts = [
      TriageDraft(label: "Reply to ann", text: "Good catch, fixed.", replyTo: target(1001).url),
      TriageDraft(label: "Reply to bob", text: "I kept the old name.", replyTo: target(1002).url),
      TriageDraft(label: "Note to carol", text: "It ships on Friday."),
    ]
    let attempt = PostAttempt(
      ref: ref, number: 1, target: target(1001), text: "Good catch, fixed it.", draftText: "Good catch, fixed.",
      label: "Reply to ann", outcome: .posting)
    let replies = [
      event(DraftReplies.targetEvent, 10, try targetData(1, 1001)),
      event(DraftReplies.targetEvent, 11, try targetData(2, 1002)),
      event(DraftReplies.postingEvent, 12, try attempt.eventData().object ?? [:]),
      event(DraftReplies.postedEvent, 13, try attempt.eventData(posted: (postedURL, 5001)).object ?? [:]),
    ]
    var f = try turn(replies + events, card: card)
    f.pr = samplePR(draft: true, checks: "PENDING")
    return f
  }

  static func targetData(_ number: Int, _ comment: Int64) throws -> [String: JSON] {
    try DraftReplies.targetData(ref: ref, number: number, .resolved(target(comment))).object ?? [:]
  }

  @Test func theBlockingItemShowsEachDraftAsTheCardDoes() throws {
    let before = try cardDrafts(try Self.mixedDrafts([]))
    try #require(
      before.map(\.post) == [
        .posted(Self.target(1001), url: Self.postedURL, text: "Good catch, fixed it."), .ready(Self.target(1002)),
        .copyOnly(reason: nil),
      ])
    let f = try Self.mixedDrafts([Self.answer(), Self.missing])

    let item = try #require(Triage.item(f, verdict(f), kind: .work))

    #expect(item.source == .rule)
    #expect(item.drafts == before)
    #expect(item.hiddenCardRef == Self.ref)
    #expect(try JSONCoding.convert(try JSON(encoding: item), to: TriageItem.self) == item)
  }

  func expectNoDrafts(_ f: SessionFacts, _ v: Verdict, sourceLocation: SourceLocation = #_sourceLocation) throws {
    let item = try #require(Triage.item(f, v, kind: .work), sourceLocation: sourceLocation)
    #expect(item.drafts.isEmpty, sourceLocation: sourceLocation)
    #expect(Triage.sessionDrafts(f, v).isEmpty, sourceLocation: sourceLocation)
    #expect(!DraftReplies.mayBeChecking(f, v), sourceLocation: sourceLocation)
  }

  /// The prompt's own item comes first, and a post needs the item that shows the draft.
  @Test(arguments: [touch, ask(id: nil)], [[], [missing]])
  func anOpenPromptHidesTheAnsweredCardsDrafts(_ prompt: [String: JSON], _ block: [Event]) throws {
    let f = try Self.turn([Self.answer(), event("PermissionRequest", 90, prompt)] + block)
    try #require(f.hasBlockingPrompt && f.sessionSummary != nil)

    try expectNoDrafts(f, verdict(f))
  }

  /// A prompt can open after sbd evaluated the verdict that says what blocks Claude.
  @Test func aPromptHidesTheDraftsUnderABlockedClaudesVerdict() throws {
    var f = try Self.turn([Self.answer(), Self.missing])
    let v = verdict(f)
    try #require(v.claudeBlocked)
    f.cards = [TriageConversations.card(.permission)]

    try expectNoDrafts(f, v)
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

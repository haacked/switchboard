import Foundation
import Testing

@testable import SwitchboardCore

/// The options of an item that sbd wrote from the last reply while sbd holds an answer to it (#1131).
@Suite struct HeldReplyAnswerTests {
  typealias Cards = HeldCardAnswerTests

  static let text = Cards.text
  static let fallback = [opPrompt(1, "go"), stop(2, 2, proseQuestion)]
  static let summarized = fallback + [triageEvent(2, options: [postgres])]

  static func sent(_ ref: String = "stop:2") -> Event {
    Cards.sent(text, answers: ref)
  }

  /// Item shapes that sbd writes from the last reply, with the ref and the source of each.
  enum Shape: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case fallback, summary, keptAsk, afterEscape, askedAbout

    var ref: String { self == .afterEscape ? "stop:0" : "stop:2" }
    var source: TriageSource { self == .fallback || self == .afterEscape ? .fallback : .summary }
    var testDescription: String { rawValue }

    func events() throws -> [Event] {
      switch self {
      case .fallback: return HeldReplyAnswerTests.fallback
      case .summary: return HeldReplyAnswerTests.summarized
      case .keptAsk: return HeldReplyAnswerTests.summarized + HeldReplyAnswerTests.jobReportTurn
      case .afterEscape: return HeldReplyAnswerTests.fallback + [opPrompt(10, "hm"), event("idle", 20)]
      case .askedAbout: return try HeldReplyAnswerTests.askedAbout(source: .summary)
      }
    }
  }

  static let reportText = "<task-notification>\n<status>completed</status>\n</task-notification>"
  static let jobReportTurn = [opPrompt(30, reportText), stop(31, 31, "The job finished.")]

  /// A question about one of the item's decisions. Its prompt sets `lastStop` to 0, and the ask keeps the item.
  static func askedAbout(source: TriageSource) throws -> [Event] {
    let question = "About decision 2: why?"
    let shown = TriageItem(
      title: "Pick", kind: .decision, summary: "It asks.",
      options: [TriageOption(label: "Postgres", action: .send, message: text)], source: source, ref: "stop:2")
    let ask = DecisionAsk(
      ref: "stop:2", number: 2, askId: "ask-1", text: "Why?", message: question,
      verdict: .init(state: .needsYou, reason: "Pick a way"), item: shown)
    return summarized + [
      decisionsOpened(4, t: 4, ref: "stop:2"), event("decision_asked", 5, try JSON(encoding: ask).object ?? [:]),
      opPrompt(6, question),
    ]
  }

  /// The item after `later`, under the verdict from before it, because a paste on its way hides the item.
  static func item(_ base: [Event], _ later: [Event]) throws -> TriageItem {
    let before = SessionReplay.replaying(base, session: session()).facts
    let after = SessionReplay.replaying(base + later, session: session()).facts
    return try #require(Triage.item(after, Attention.evaluate(session(), before, now: 1000), kind: .work))
  }

  // MARK: Which item an answer names

  @Test(arguments: Shape.allCases)
  func anAnswerHoldsEachItemFromTheLastReply(_ shape: Shape) throws {
    let base = try shape.events()
    let free = try Self.item(base, [])
    try #require(free.ref == shape.ref && free.source == shape.source, "\(free.ref) \(free.source)")

    #expect(!free.answerHeld)
    #expect(facts(base).namesAnswerableItem(shape.ref))
    #expect(try Self.item(base, [Self.sent(shape.ref)]).answerHeld)
    #expect(try !Self.item(base, [Self.sent("stop:9")]).answerHeld)
  }

  @Test(arguments: [TriageSource.card, .rule, .report])
  func aMessageDoesNotAnswerAnotherItemThatAQuestionKeeps(_ source: TriageSource) throws {
    #expect(!facts(try Self.askedAbout(source: source)).namesAnswerableItem("stop:2"))
  }

  static let reportPrompt = jobReportTurn[0]
  static let peerPrompt = opPrompt(30, "<cross-session-message from=\"s2\">Go on.</cross-session-message>")
  static let sbdSent = event("sent", 29, ["text": "Check the wait.", "by": "sbd", "delivery": "queued"])
  static let noAsk = [opPrompt(1, "go"), stop(2, 2, "Done.")]

  /// The events after the reply at Stop 2, a ref that a message names, and whether a message can answer that ref.
  static let namedRefs: [(String, [Event], String, Bool)] = [
    ("asked", fallback, "stop:2", true),
    ("asked", fallback, "stop:0", false),
    ("asked", fallback, "stop:9", false),
    ("a report's turn runs", fallback + [reportPrompt], "stop:2", true),
    ("a report's turn runs", fallback + [reportPrompt], "stop:0", true),
    ("a report's turn runs", fallback + [reportPrompt], "stop:9", false),
    ("a report's turn ended without a Stop", fallback + [reportPrompt, event("idle", 40)], "stop:2", true),
    ("kept", fallback + jobReportTurn, "stop:2", true),
    ("kept", fallback + jobReportTurn, "stop:31", false),
    ("kept", fallback + jobReportTurn, "stop:0", false),
    ("a later report's turn runs", fallback + jobReportTurn + [opPrompt(40, reportText)], "stop:2", true),
    ("a later report's turn runs", fallback + jobReportTurn + [opPrompt(40, reportText)], "stop:0", false),
    ("another session's message runs", fallback + [peerPrompt], "stop:2", true),
    ("another session's message runs", fallback + [peerPrompt], "stop:0", true),
    ("another session's message ended without a Stop", fallback + [peerPrompt, event("idle", 40)], "stop:2", true),
    ("another session's message got a plain reply", fallback + [peerPrompt, stop(31, 31, "Done.")], "stop:2", false),
    ("a Stop without text followed", fallback + [stop(3, 3, "")], "stop:2", true),
    (
      "another session's message ended at a Stop without text", fallback + [peerPrompt, stop(31, 31, "")], "stop:2",
      true
    ),
    ("sbd's own message runs", fallback + [sbdSent, opPrompt(30, "Check the wait.")], "stop:2", true),
    ("the user's prompt runs", fallback + [opPrompt(30, "hm")], "stop:2", false),
    ("the user's prompt runs", fallback + [opPrompt(30, "hm")], "stop:0", true),
    ("a report's turn asked anew", fallback + [reportPrompt, stop(31, 31, proseQuestion)], "stop:2", false),
    ("a report's turn asked anew", fallback + [reportPrompt, stop(31, 31, proseQuestion)], "stop:31", true),
    ("a report after a reply that asks nothing", noAsk + [reportPrompt], "stop:2", false),
    ("a report after a reply that asks nothing", noAsk + [reportPrompt], "stop:0", true),
  ]

  @Test(arguments: namedRefs.indices)
  func aMessageAnswersTheRefOfTheLastAsk(_ row: Int) {
    let (name, events, ref, answers) = Self.namedRefs[row]

    #expect(facts(events).namesAnswerableItem(ref) == answers, "\(name), \(ref)")
  }

  @Test(arguments: [[reportPrompt, jobReportTurn[1]], [reportPrompt, event("idle", 40)]])
  func anAnswerSentDuringAReportsTurnHoldsTheItemThatComesBack(_ turn: [Event]) throws {
    let item = try Self.item(Self.fallback, [turn[0], Self.sent(), turn[1]])

    try #require(item.ref == "stop:2")
    #expect(item.answerHeld)
  }

  @Test func theModelsSummaryKeepsTheHoldOfTheFallback() throws {
    let item = try Self.item(Self.fallback, [Self.sent(), triageEvent(2, options: [postgres])])

    try #require(item.source == .summary && item.ref == "stop:2")
    #expect(item.answerHeld)
  }

  @Test func aJobReportsTurnKeepsTheHoldOfTheKeptAsk() throws {
    let item = try Self.item(Self.summarized, [Self.sent()] + Self.jobReportTurn)

    try #require(item.ref == "stop:2")
    #expect(item.answerHeld)
  }

  @Test func aNewReplyStartsWithoutAHeldAnswer() throws {
    let item = try Self.item(Self.fallback, [Self.sent(), opPrompt(40, "go on"), stop(41, 41, proseQuestion)])

    try #require(item.ref == "stop:41")
    #expect(!item.answerHeld)
  }

  // MARK: The answer's delivery

  @Test(arguments: ["delivered", "delivery_unknown"])
  func theItemIsFreeOnceSbdHoldsNoAnswer(_ end: String) throws {
    #expect(try !Self.item(Self.fallback, [Self.sent(), Cards.after("pasting"), Cards.after(end)]).answerHeld)
  }

  @Test(
    arguments: [
      ([], true), ([Cards.after("delivered", "My decisions")], false),
      ([Cards.after("delivery_unknown", "My decisions")], false),
    ] as [([Event], Bool)])
  func aSubmittedListHoldsItsItemWhileItIsSending(_ later: [Event], _ held: Bool) throws {
    let submitted = AnsweredSummaryCardTests.submitted(ref: "stop:2")

    #expect(try Self.item(Self.summarized, [submitted] + later).answerHeld == held)
  }

  // MARK: Which options hold

  @Test(arguments: everySource.compactMap { $0 }, TriageAction.allCases)
  func onlyTheItemsOwnMessageOptionsHoldForAnAnswer(_ source: TriageSource, _ action: TriageAction) {
    var option = TriageOption(label: "Go", action: action)
    var item = TriageItem(title: "t", kind: .decision, summary: "s", options: [option], source: source)

    #expect(!item.holdsAnswer(for: option))
    item.answerHeld = true

    let answerable = [.session, .summary, .fallback].contains(source)
    #expect(item.answersCard(option) == (answerable && !action.isReviewThreads))
    #expect(item.holdsAnswer(for: option) == (answerable && [.send, .reply].contains(action)))
    option.byRule = true
    #expect(!item.answersCard(option))
    #expect(!item.holdsAnswer(for: option))
  }
}

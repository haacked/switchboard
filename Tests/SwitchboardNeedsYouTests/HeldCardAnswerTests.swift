import Foundation
import Testing

@testable import SwitchboardCore

/// The options of the session's own summary card while sbd holds an answer to it (#1103).
@Suite struct HeldCardAnswerTests {
  static let text = "Fix it."
  static let list = AnsweredSummaryCardTests.card(decisions: 2)

  static func sent(
    _ text: String = text, _ delivery: Delivery = .queued, answers: String? = AnsweredSummaryCardTests.ref,
    awaits: Bool = true
  ) -> Event {
    var data: [String: JSON] = ["text": .string(text), "delivery": .string(delivery.rawValue), "by": "you"]
    if delivery == .pasted, awaits { data[Delivery.awaitsDeliveredKey] = true }
    if let answers { data[Triage.answersKey] = .string(answers) }
    return event("sent", 50, data)
  }

  static func after(_ kind: String, _ text: String = text) -> Event { event(kind, 60, ["text": .string(text)]) }

  static func replayed(_ events: [Event], card: TriageSummary = AnsweredSummaryCardTests.card()) throws
    -> SessionReplay
  {
    .replaying(try AnsweredSummaryCardTests.log(events, card: card), session: session())
  }

  /// Whether the card's item says that sbd holds an answer. The verdict is the one from before the answer, because a
  /// paste on its way or a blocked claude hides the card.
  static func held(_ f: SessionFacts, sourceLocation: SourceLocation = #_sourceLocation) throws -> Bool {
    let shown = Attention.evaluate(session(), try AnsweredSummaryCardTests.turn([]), now: 1000)
    let item = try #require(Triage.item(f, shown, kind: .work), sourceLocation: sourceLocation)
    try #require(item.source == .session, sourceLocation: sourceLocation)
    return item.answerHeld
  }

  // MARK: The answer's delivery

  /// The card's item is marked held exactly while the queue or a running paste has the message.
  @Test(
    arguments: [
      (Named("queued", [sent()]), true),
      (Named("pasted", [sent(text, .pasted)]), true),
      (Named("a running paste", [sent(), after("pasting")]), true),
      (Named("a failed paste", [sent(), after("pasting"), after("requeued")]), true),
      (Named("another message delivered", [sent(), after("delivered", "Report from s2.")]), true),
      (Named("one of two answers delivered", [sent(), sent("Skip it."), after("pasting"), after("delivered")]), true),
      (Named("one of two equal answers delivered", [sent(), sent(), after("pasting"), after("delivered")]), true),
      (Named("one of two equal answers lost", [sent(), sent(), after("pasting"), after("delivery_unknown")]), true),
      (
        Named("an equal message that is no answer delivered", [sent(answers: nil), sent(), after("delivered")]), true
      ),
      (Named("no answer", []), false),
      (Named("delivered", [sent(), after("pasting"), after("delivered")]), false),
      (Named("delivery unknown", [sent(), after("pasting"), after("delivery_unknown")]), false),
      (Named("both equal answers delivered", [sent(), sent(), after("delivered"), after("delivered")]), false),
      (Named("passed to a launch", [sent(text, .resumed)]), false),
      (Named("pasted by an older sbd", [sent(text, .pasted, awaits: false)]), false),
    ] as [(Named<[Event]>, Bool)], [0, 2])
  func theCardIsHeldWhileSbdHasTheAnswer(_ shape: (Named<[Event]>, Bool), decisions: Int) throws {
    let replay = try Self.replayed(shape.0.value, card: AnsweredSummaryCardTests.card(decisions: decisions))

    try #require(shape.1 == !(replay.pending + replay.uncertain).isEmpty)

    #expect(try Self.held(replay.facts) == shape.1)
  }

  @Test(arguments: [nil, "summary:9"] as [String?])
  func aMessageThatDoesNotAnswerTheCardLeavesItsOptionsOn(answers: String?) throws {
    #expect(try !Self.held(try Self.replayed([Self.sent(answers: answers)]).facts))
  }

  /// The queue still has the message that isn't an answer.
  @Test func theCardIsFreeOnceItsAnswerIsDeliveredBeforeAnEqualMessage() throws {
    let replay = try Self.replayed([Self.sent(), Self.sent(answers: nil), Self.after("delivered")])

    try #require(replay.pending == [Self.text])
    #expect(try !Self.held(replay.facts))
  }

  @Test func aNewCardStartsWithoutAHeldAnswer() throws {
    let next = try summaryEvent(70, 70, AnsweredSummaryCardTests.card())

    #expect(try !Self.held(try Self.replayed([Self.sent(), next]).facts))
  }

  @Test func aSavedReplayKeepsTheHeldAnswerUntilItsDelivery() throws {
    let saved = try JSONCoding.encode(try Self.replayed([Self.sent(), Self.after("pasting")]))
    var replay = try JSONCoding.decode(SessionReplay.self, from: saved)

    #expect(try Self.held(replay.facts))
    replay.apply(Self.after("delivered"), session: session())
    #expect(try !Self.held(replay.facts))
  }

  // MARK: A launch that never read the answer

  /// The ways that a launch ends before claude reads its prompt.
  enum FailedLaunch: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case trust, account, servers, codeMode

    func events(_ prompt: String) -> [Event] {
      switch self {
      case .trust: trustLaunch(prompt: prompt) + [trustClosed(prompt: prompt)]
      case .account: accountLaunch(prompt: prompt) + [accountClosed(prompt: prompt)]
      case .servers: serversLaunch(prompt: prompt) + [serversClosed(prompt: prompt)]
      case .codeMode: codeModeRefusedResume(prompt: prompt)
      }
    }

    var testDescription: String { rawValue }
  }

  @Test(arguments: FailedLaunch.allCases, [0, 2])
  func anAnswerThatAFailedLaunchPutsBackIsHeldUntilItsDelivery(_ launch: FailedLaunch, decisions: Int) throws {
    let card = AnsweredSummaryCardTests.card(decisions: decisions)
    let back = [Self.sent(Self.text, .resumed)] + launch.events(Self.text)

    let queued = try Self.replayed(back, card: card)
    try #require(queued.pending == [Self.text])
    #expect(try Self.held(queued.facts))

    let delivered = try Self.replayed(back + [Self.after("pasting"), Self.after("delivered")], card: card)
    #expect(try !Self.held(delivered.facts))
  }

  @Test(arguments: FailedLaunch.allCases)
  func anotherPromptThatAFailedLaunchPutsBackIsNoAnswer(_ launch: FailedLaunch) throws {
    let other = "Report from s2."
    let events = [Self.sent(other, .resumed, answers: nil)] + launch.events(other)

    #expect(try !Self.held(try Self.replayed(events).facts))
  }

  /// The launch's prompt is ahead of the answer in the queue, so the first delivery is the prompt's.
  @Test(arguments: FailedLaunch.allCases)
  func anEqualPromptThatAFailedLaunchPutsBackLeavesTheAnswerHeld(_ launch: FailedLaunch) throws {
    let events =
      [Self.sent(Self.text, .resumed, answers: nil)] + launch.events(Self.text)
      + [Self.sent(), Self.after("delivered")]

    #expect(try Self.held(try Self.replayed(events).facts))
    #expect(try !Self.held(try Self.replayed(events + [Self.after("delivered")]).facts))
  }

  /// A failed launch puts back the prompt of the last launch. The card is held only when that launch's message
  /// answered it, whatever equal messages came before.
  @Test(
    arguments: [
      (Named("the answer's own launch", [sent(text, .resumed)]), true),
      (
        Named("the answer's launch after a plain launch", [sent(text, .resumed, answers: nil), sent(text, .resumed)]),
        true
      ),
      (
        Named(
          "the answer's launch after an equal delivered message",
          [sent(answers: nil), after("pasting"), after("delivered"), sent(text, .resumed)]), true
      ),
      (
        Named(
          "a plain launch after an equal delivered answer",
          [sent(), after("pasting"), after("delivered"), sent(text, .resumed, answers: nil)]), false
      ),
      (
        Named("a plain launch after the answer's launch", [sent(text, .resumed), sent(text, .resumed, answers: nil)]),
        false
      ),
      // The log names the prompt by its text alone, so the equal answer is the only message that it can mean.
      (
        Named(
          "a launch without a sent event after an equal delivered answer",
          [sent(), after("pasting"), after("delivered")]), true
      ),
    ] as [(Named<[Event]>, Bool)], FailedLaunch.allCases)
  func aFailedLaunchHoldsTheCardOnlyForItsOwnAnswer(_ shape: (Named<[Event]>, Bool), _ launch: FailedLaunch) throws {
    let back = shape.0.value + launch.events(Self.text)

    let queued = try Self.replayed(back)
    try #require(queued.pending == [Self.text])
    #expect(try Self.held(queued.facts) == shape.1)

    let delivered = try Self.replayed(back + [Self.after("pasting"), Self.after("delivered")])
    #expect(try !Self.held(delivered.facts))
  }

  @Test func onlyTheLastLaunchThatAnswersNoCardIsKept() throws {
    let launches = (0..<3).map { _ in Self.sent(Self.text, .resumed, answers: nil) }

    #expect(try Self.replayed(launches).facts.trackedMessages?.value.count == 1)
  }

  /// The answer in the terminal let claude read the launch's prompt.
  @Test func anAccountDialogThatLeftTheScreenPutsNoAnswerBack() throws {
    let events =
      [Self.sent(Self.text, .resumed)] + accountLaunch(prompt: Self.text) + [accountClosed(prompt: nil, left: true)]

    #expect(try !Self.held(try Self.replayed(events).facts))
  }

  // MARK: Decision lists

  @Test(
    arguments: [
      (Named("queued", [AnsweredSummaryCardTests.submitted()]), true),
      (Named("pasted", [AnsweredSummaryCardTests.submitted(delivery: "pasted")]), true),
      (Named("delivered", [AnsweredSummaryCardTests.submitted(), after("delivered", "My decisions")]), false),
      (Named("unknown", [AnsweredSummaryCardTests.submitted(), after("delivery_unknown", "My decisions")]), false),
      (Named("passed to a launch", [AnsweredSummaryCardTests.submitted(delivery: "resumed")]), false),
      (Named("an earlier list", [AnsweredSummaryCardTests.submitted(ref: "summary:9")]), false),
    ] as [(Named<[Event]>, Bool)])
  func aSubmittedListHoldsItsCardWhileItIsSending(_ shape: (Named<[Event]>, Bool)) throws {
    #expect(try Self.held(AnsweredSummaryCardTests.turn(shape.0.value, card: Self.list)) == shape.1)
  }

  @Test(arguments: FailedLaunch.allCases)
  func aSubmitThatAFailedLaunchPutsBackIsHeldUntilItsDelivery(_ launch: FailedLaunch) throws {
    let back = [AnsweredSummaryCardTests.submitted(delivery: "resumed")] + launch.events("My decisions")

    #expect(try Self.held(AnsweredSummaryCardTests.turn(back, card: Self.list)))
    let delivered = back + [Self.after("delivered", "My decisions")]
    #expect(try !Self.held(AnsweredSummaryCardTests.turn(delivered, card: Self.list)))
  }

  /// The pause stopped claude before it read the launch's prompt, so sbd queued the prompt again.
  @Test func aSubmitThatAPausePutsBackIsHeldUntilItsDelivery() throws {
    let again: [String: JSON] = [
      "text": "My decisions", "delivery": "queued", "by": "you", "held": true, "first": true, "resends": 1,
    ]
    let back = [AnsweredSummaryCardTests.submitted(delivery: "resumed"), event("sent", 70, again)]

    #expect(try Self.held(AnsweredSummaryCardTests.turn(back, card: Self.list)))
    let delivered = back + [Self.after("delivered", "My decisions")]
    #expect(try !Self.held(AnsweredSummaryCardTests.turn(delivered, card: Self.list)))
  }

  // MARK: The item

  /// The item that says what blocks Claude is not the card.
  @Test func theItemThatHidesTheAnsweredCardIsNotHeld() throws {
    let f = try AnsweredSummaryCardTests.turn([Self.sent(), AnsweredSummaryCardTests.missing])
    let item = try #require(Triage.item(f, Attention.evaluate(session(), f, now: 1000), kind: .work))

    #expect(item.source == .rule)
    #expect(!item.answerHeld)
  }

  @Test(arguments: TriageAction.allCases, [false, true])
  func onlyTheCardsOwnMessageOptionsHoldForAnAnswer(_ action: TriageAction, byRule: Bool) {
    var option = TriageOption(label: "Go", action: action)
    if byRule { option.byRule = true }
    var item = TriageItem(title: "t", kind: .decision, summary: "s", options: [option], source: .session)

    #expect(!item.holdsAnswer(for: option))
    item.answerHeld = true
    #expect(item.holdsAnswer(for: option) == (!byRule && [.send, .reply].contains(action)))
  }

  @Test(arguments: [false, true])
  func theItemEncodesTheFlagOnlyWhenItIsSet(held: Bool) throws {
    var item = TriageItem(title: "t", kind: .decision, summary: "s", source: .session)
    item.answerHeld = held

    let json = try JSON(encoding: item)

    #expect(json["answerHeld"] == (held ? true : nil))
    #expect(try JSONCoding.convert(json, to: TriageItem.self) == item)
  }
}

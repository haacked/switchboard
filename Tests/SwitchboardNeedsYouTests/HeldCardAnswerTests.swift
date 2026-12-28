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
      (
        Named(
          "found delivered after a failed paste", [sent(), after("pasting"), after("requeued"), after("delivered")]),
        false
      ),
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

    try #require(replay.pending.map(\.text) == [Self.text])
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
    try #require(queued.pending.map(\.text) == [Self.text])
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
    try #require(queued.pending.map(\.text) == [Self.text])
    #expect(try Self.held(queued.facts) == shape.1)

    let delivered = try Self.replayed(back + [Self.after("pasting"), Self.after("delivered")])
    #expect(try !Self.held(delivered.facts))
  }

  @Test func onlyTheLastLaunchThatAnswersNoCardIsKept() throws {
    let launches = (0..<3).map { _ in Self.sent(Self.text, .resumed, answers: nil) }

    #expect(try Self.replayed(launches).facts.trackedMessages?.value.count == 1)
  }

  @Test func onlyTheLastLaunchPromptWithoutASentEventIsKept() throws {
    let launches = (0..<3).flatMap { _ in Self.launch(.codeMode, sent: nil).prefix(1) }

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

  /// Claude read the submit, or its paste landed. A later launch with the same text is another message.
  @Test(
    arguments: [
      Named("pasted", [AnsweredSummaryCardTests.submitted(), after("delivered", "My decisions")]),
      Named("launched and read", relaunched + [event("UserPromptSubmit", 61, ["prompt": "My decisions"])]),
    ], FailedLaunch.allCases)
  func anUnreadLaunchLeavesAConfirmedSubmitDelivered(_ confirmed: Named<[Event]>, _ launch: FailedLaunch) throws {
    let f = try AnsweredSummaryCardTests.turn(
      confirmed.value + Self.launch(launch, sent: nil, prompt: "My decisions"), card: Self.list)

    #expect(f.decisionsDelivery == .delivered)
  }

  @Test func anEqualMessageThatAPauseQueuesAgainLeavesAConfirmedSubmitDelivered() throws {
    let again = event(
      "sent", 70, ["text": "My decisions", "delivery": "queued", "by": "you", "held": true, "resends": 1])
    let f = try AnsweredSummaryCardTests.turn(
      [AnsweredSummaryCardTests.submitted(), Self.after("delivered", "My decisions"), again], card: Self.list)

    #expect(f.decisionsDelivery == .delivered)
  }

  // MARK: Equal messages (#1149)

  /// `event` with the id that the log gave it, which another event's `sent` or `resends` names.
  static func logged(_ id: Int64, _ event: Event, _ fields: [String: JSON] = [:]) -> Event {
    let data = (event.data.object ?? [:]).merging(fields) { $1 }
    return Event(id: id, session: event.session, t: event.t, kind: event.kind, data: .object(data))
  }

  /// The events of a failed launch whose `started` or `resumed` event names the `sent` event of its prompt, or null.
  static func launch(_ launch: FailedLaunch, sent: Int64?, prompt: String = text) -> [Event] {
    launch.events(prompt).map {
      guard ["started", "resumed"].contains($0.kind) else { return $0 }
      return logged(0, $0, ["sent": sent.map { .number(Double($0)) } ?? .null])
    }
  }

  static let deliveredAnswer = [logged(30, sent()), after("pasting"), after("delivered")]

  /// `sb resume --prompt` passes its text to claude and records no `sent` event for it.
  @Test(arguments: FailedLaunch.allCases)
  func aLaunchPromptWithoutASentEventHoldsNoEqualAnswer(_ launch: FailedLaunch) throws {
    let replay = try Self.replayed(Self.deliveredAnswer + Self.launch(launch, sent: nil))

    try #require(replay.pending.map(\.text) == [Self.text])
    #expect(try !Self.held(replay.facts))
  }

  /// The equal answer launched claude, but that start failed.
  @Test(arguments: FailedLaunch.allCases)
  func aLaunchAfterAStartThatFailedHoldsOnlyItsOwnPrompt(_ launch: FailedLaunch) throws {
    let events = [Self.logged(30, Self.sent(Self.text, .resumed))] + Self.launch(launch, sent: nil)

    #expect(try !Self.held(try Self.replayed(events).facts))
  }

  @Test(arguments: FailedLaunch.allCases)
  func aLaunchThatNamesItsAnswerHoldsIt(_ launch: FailedLaunch) throws {
    let own = [Self.logged(40, Self.sent(Self.text, .resumed))] + Self.launch(launch, sent: 40)

    #expect(try Self.held(try Self.replayed(own).facts))
    #expect(try Self.held(try Self.replayed(Self.deliveredAnswer + own).facts))
  }

  /// A pause queues an unread launch prompt again. An older sbd recorded that without the item that the prompt answers.
  static func heldAgain(resends: Int64) -> Event {
    logged(
      50, sent(text, .queued, answers: nil), ["held": true, "first": true, "resends": .number(Double(resends))])
  }

  @Test func anAnswerThatAnOlderPauseQueuedAgainIsHeldUntilItsDelivery() throws {
    let events = [Self.logged(40, Self.sent(Self.text, .resumed)), Self.heldAgain(resends: 40)]

    #expect(try Self.held(try Self.replayed(events).facts))
    #expect(try !Self.held(try Self.replayed(events + [Self.after("pasting"), Self.after("delivered")]).facts))
  }

  /// The message that the pause queued again answered nothing, and an earlier answer has the same text.
  @Test func anotherMessageThatAPauseQueuedAgainHoldsNoEqualAnswer() throws {
    let events =
      Self.deliveredAnswer + [
        Self.logged(40, Self.sent(Self.text, .resumed, answers: nil)), Self.heldAgain(resends: 40),
      ]

    #expect(try !Self.held(try Self.replayed(events).facts))
  }

  /// A resume message goes to the front of the queue while the answer's paste runs.
  static let front = logged(41, sent(answers: nil), ["first": true])

  @Test(
    arguments: [
      (Named("the paste lands", [after("pasting"), front, after("delivered")]), false),
      (Named("the paste is lost", [after("pasting"), front, after("delivery_unknown")]), false),
      (Named("the paste runs", [after("pasting"), front]), true),
      (
        Named(
          "the paste fails, and the next one lands",
          [
            after("pasting"), front, after("requeued"), after("pasting"), after("delivered"),
          ]), false
      ),
      (
        Named(
          "the paste fails, and sbd pastes the answer after it",
          [
            after("pasting"), front, after("requeued"), logged(0, after("pasting"), ["sent": 30]), after("delivered"),
          ]), false
      ),
      // sbd takes the answer from the queue before it records `pasting`.
      (
        Named(
          "the message arrives before `pasting`",
          [
            front, logged(0, after("pasting"), ["sent": 30]), after("delivered"),
          ]), false
      ),
      (
        Named(
          "the other message is pasted",
          [
            front, logged(0, after("pasting"), ["sent": 41]), after("delivered"),
          ]), true
      ),
      (
        Named(
          "the events name no `sent` event",
          [logged(0, after("pasting"), ["sent": .null]), logged(0, after("delivered"), ["sent": .null])]), false
      ),
      (Named("an older log without `pasting`", [front, after("delivered")]), true),
    ] as [(Named<[Event]>, Bool)])
  func aPasteEndsTheHoldOfItsOwnMessage(_ shape: (Named<[Event]>, Bool)) throws {
    let replay = try Self.replayed([Self.logged(30, Self.sent())] + shape.0.value)

    #expect(try Self.held(replay.facts) == shape.1)
  }

  @Test func aSavedReplayKeepsWhichMessageIsBeingPasted() throws {
    let saved = try JSONCoding.encode(
      try Self.replayed([Self.logged(30, Self.sent()), Self.after("pasting"), Self.front]))
    var replay = try JSONCoding.decode(SessionReplay.self, from: saved)

    replay.apply(Self.after("delivered"), session: session())

    #expect(try !Self.held(replay.facts))
  }

  /// A message that sbd launched claude with, or tried to.
  enum Prompt: String, CaseIterable, Sendable, CustomTestStringConvertible {
    case answer, plain, none

    /// The message's `sent` event with the id `id`, which answers the card that `ref` names. A prompt of
    /// `sb resume --prompt`, and no attempt, have none.
    func sent(_ id: Int64, answers ref: String = AnsweredSummaryCardTests.ref) -> [Event] {
      self == .none ? [] : [logged(id, HeldCardAnswerTests.sent(text, .resumed, answers: self == .answer ? ref : nil))]
    }

    var testDescription: String { rawValue }
  }

  /// `deliver` records a message's `sent` event before it starts claude with the message, and that start can fail.
  /// The failed attempt comes while the pane of the last launch is still unread. Only a Code Mode refusal can
  /// follow it, because `deliver` closes a stopped claude's startup dialog before it records the `sent` event.
  /// `sb summary set` can record a new card before the attempt, and the attempt can answer that card.
  @Test(
    arguments: Prompt.allCases.flatMap { launched in
      Prompt.allCases.map { Named("\(launched), then \($0)", [launched, $0]) }
    },
    [false, true])
  func anUnreadLaunchPutsBackTheMessageThatItsEventNames(_ prompts: Named<[Prompt]>, newCard: Bool) throws {
    let (launched, failed) = (prompts.value[0], prompts.value[1])
    let shown = newCard ? "summary:70" : AnsweredSummaryCardTests.ref
    var events = launched.sent(40) + Self.launch(.codeMode, sent: launched == .none ? nil : 40)
    let closed = events.removeLast()
    if newCard { events.append(try summaryEvent(70, 70, AnsweredSummaryCardTests.card())) }
    events += failed.sent(42, answers: shown)
    let answered = launched == .answer

    let unread = try Self.replayed(events).facts
    #expect(unread.launchAnswered(AnsweredSummaryCardTests.ref) == answered)
    #expect(unread.launchAnswered(shown) == (answered && !newCard))
    let queued = try Self.replayed(events + [closed])
    try #require(queued.pending.map(\.text) == [Self.text])
    #expect(try Self.held(queued.facts) == (answered && !newCard))
    let delivered = try Self.replayed(events + [closed, Self.after("pasting"), Self.after("delivered")])
    #expect(try !Self.held(delivered.facts))
  }

  /// The second launch's event names its own message, so the first launch's message is no longer the launch's prompt.
  @Test(arguments: [true, false], FailedLaunch.allCases)
  func anUnreadLaunchAfterAnotherPutsBackItsOwnMessage(answers: Bool, _ launch: FailedLaunch) throws {
    let ref = AnsweredSummaryCardTests.ref
    let first = try #require(Self.launch(launch, sent: 30).first { ["started", "resumed"].contains($0.kind) })
    let events =
      [Self.logged(30, Self.sent(Self.text, .resumed, answers: answers ? nil : ref)), first]
      + [Self.logged(40, Self.sent(Self.text, .resumed, answers: answers ? ref : nil))] + Self.launch(launch, sent: 40)

    #expect(try Self.held(try Self.replayed(events).facts) == answers)
  }

  // MARK: An equal message beside a submit (#1149)

  static let decisions = "My decisions"

  static func queued(_ id: Int64, first: Bool = false) -> Event {
    logged(id, sent(decisions, .queued, answers: nil), first ? ["first": true] : [:])
  }

  static func pasting(_ id: Int64) -> Event { logged(0, after("pasting", decisions), ["sent": .number(Double(id))]) }

  /// The submit's message has the `sent` id 40, and an equal message has 42.
  static let submit = [queued(40), AnsweredSummaryCardTests.submitted()]
  static let lost = submit + [pasting(40), after("delivery_unknown", decisions)]
  static let resent = lost + [queued(44)]
  /// `sb resume --prompt` records no `sent` event for its prompt, so the paste of the prompt that claude refused
  /// names none.
  static let refusedPrompt = launch(.codeMode, sent: nil, prompt: decisions)
  static let refused = launch(.codeMode, sent: 44, prompt: decisions)
  /// An equal message after an unknown delivery reads as a resend, and this one started claude.
  static let relaunched = lost + [logged(44, sent(decisions, .resumed, answers: nil)), refused[0]]
  static let putBack = logged(50, queued(0, first: true), ["held": true, "resends": 44])

  /// The submit's delivery follows the paste of the submit's own message.
  @Test(
    arguments: [
      (
        Named(
          "an equal message in front lands",
          submit + [queued(42, first: true), pasting(42), after("delivered", decisions)]), .sending
      ),
      (
        Named(
          "an equal message in front is lost",
          submit + [queued(42, first: true), pasting(42), after("delivery_unknown", decisions)]), .sending
      ),
      (
        Named(
          "both land",
          submit + [
            queued(42, first: true), pasting(42), after("delivered", decisions), pasting(40),
            after("delivered", decisions),
          ]), .delivered
      ),
      (
        Named(
          "the submit lands ahead of an equal message",
          submit + [queued(42), pasting(40), after("delivered", decisions)]), .delivered
      ),
      (
        Named(
          "the submit is lost ahead of an equal message",
          submit + [queued(42), pasting(40), after("delivery_unknown", decisions)]), .unknown
      ),
      (
        Named(
          "a failed paste of an equal message",
          submit + [queued(42, first: true), pasting(42), after("requeued", decisions)]), .sending
      ),
      (
        Named(
          "the submit is found delivered after a failed paste",
          submit + [pasting(40), after("requeued", decisions), after("delivered", decisions)]), .delivered
      ),
      // sbd rebuilt the submit's message from its text after a restart, so `pasting` names no `sent` event.
      (
        Named(
          "a rebuilt submit lands after an equal message went in front",
          submit + [queued(42, first: true), after("pasting", decisions), after("delivered", decisions)]), .delivered
      ),
      (
        Named(
          "a rebuilt submit is lost after an equal message went in front",
          submit + [queued(42, first: true), after("pasting", decisions), after("delivery_unknown", decisions)]),
        .unknown
      ),
      (
        Named(
          "an equal message lands in front of a submit that a refused launch put back",
          [
            logged(40, sent(decisions, .resumed, answers: nil)),
            AnsweredSummaryCardTests.submitted(delivery: "resumed"),
          ]
            + launch(.codeMode, sent: 40, prompt: decisions)
            + [queued(42, first: true), pasting(42), after("delivered", decisions)]), .sending
      ),
      (Named("a resend", resent), .sending),
      (
        Named(
          "an equal message lands in front of a resend",
          resent + [queued(46, first: true), pasting(46), after("delivered", decisions)]), .sending
      ),
      (Named("a resend lands", resent + [pasting(44), after("delivered", decisions)]), .delivered),
      (
        Named(
          "a refused prompt without a sent event lands in front of the submit",
          refusedPrompt + submit + [after("pasting", decisions), after("delivered", decisions)]), .sending
      ),
      (
        Named(
          "a refused prompt without a sent event is lost in front of the submit",
          refusedPrompt + submit + [after("pasting", decisions), after("delivery_unknown", decisions)]), .sending
      ),
      (
        Named(
          "a refused prompt without a sent event lands after it went in front of the submit",
          [refusedPrompt[0]] + submit + [refusedPrompt[1], after("pasting", decisions), after("delivered", decisions)]),
        .sending
      ),
      (
        Named(
          "the submit lands after a refused prompt without a sent event",
          refusedPrompt + submit + [
            after("pasting", decisions), after("delivered", decisions), pasting(40), after("delivered", decisions),
          ]), .delivered
      ),
      (Named("an equal message starts claude", relaunched), .delivered),
      (Named("a refused launch puts back the equal message that started claude", relaunched + [refused[1]]), .sending),
      (
        Named(
          "the equal message that a refused launch put back lands",
          relaunched + [refused[1], pasting(44), after("delivered", decisions)]), .delivered
      ),
      (Named("a pause puts back the equal message that started claude", relaunched + [putBack]), .sending),
      (
        Named(
          "the equal message that a pause put back lands in front of a later one",
          relaunched + [putBack, logged(52, queued(0), ["held": true]), pasting(50), after("delivered", decisions)]),
        .delivered
      ),
      // A resume message goes to the front of the queue, and this one reads as a resend.
      (
        Named(
          "a resume message with the submit's text lands in front of an equal message",
          submit + [
            queued(42), pasting(40), after("delivery_unknown", decisions), queued(44, first: true), pasting(44),
            after("delivered", decisions),
          ]), .delivered
      ),
      // The log names no message, so the oldest one with the text is the one that landed.
      (Named("an older log without `pasting`", submit + [queued(42), after("delivered", decisions)]), .delivered),
    ] as [(Named<[Event]>, DecisionsDelivery)])
  func aPasteOfAnEqualMessageLeavesTheSubmitsDelivery(_ shape: (Named<[Event]>, DecisionsDelivery)) throws {
    let f = try AnsweredSummaryCardTests.turn(shape.0.value, card: Self.list)

    #expect(f.decisionsDelivery == shape.1)
    #expect(try Self.held(f) == (shape.1 == .sending))
  }

  // MARK: The item

  /// The item that says what blocks Claude is not the card.
  @Test func theItemThatHidesTheAnsweredCardIsNotHeld() throws {
    let f = try AnsweredSummaryCardTests.turn([Self.sent(), AnsweredSummaryCardTests.missing])
    let item = try #require(Triage.item(f, Attention.evaluate(session(), f, now: 1000), kind: .work))

    #expect(item.source == .rule)
    #expect(!item.answerHeld)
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

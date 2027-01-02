import AppKit
import SwiftUI
import Testing

@testable import SwitchboardApp
@testable import SwitchboardCore

// `InboxCard` and the element helpers, such as `reading`, are in ApprovalCardTests.swift.

// MARK: - Names on the card

@MainActor
private enum StepNames {
  static let skip = "Skip"
  static let ask = "Ask about this"
  static let typedAnswer = "Type another answer"
  static let pressReturn = "Press Return to use this answer"
  static let askField = "Ask the session a question"
  static let messageField = "Message Claude…"
  static let showAll = "Show all"
  static let closeAsk = "Close"
  static let unsentQuestion = "Unsent question"

  static func skip(_ name: String) -> String { "Skip \(name)" }
  static func answer(_ name: String) -> String { "Answer \(name) with the typed text" }
  static func askSession(_ name: String) -> String { "Ask the session about \(name)" }
  static func edit(_ name: String) -> String { "Edit \(name)" }
  static func notes(_ count: Int) -> String { "\(count) note\(count == 1 ? "" : "s") to read first" }

  /// The visible text of a step, such as "1. Counters". VoiceOver reads the step's label instead.
  static func title(_ decision: PendingDecision) -> String { DecisionStepStrip.title(decision) }

  /// How many columns the strip gives `count` steps in `width` points.
  static func columns(_ count: Int, width: CGFloat) -> Int { DecisionStepStrip.columns(count: count, width: width) }

  /// The buttons of the strip, in the order of the steps. A step's label starts with its name, and Review's is
  /// "Review", which the last step's Next button also has.
  static func steps(_ names: [String], in elements: [HostedElement]) throws -> [HostedElement] {
    try names.map { name in
      try #require(elements.first { $0.role == "AXButton" && $0.label.hasPrefix("\(name), step ") }, "no step \(name)")
    } + [try #require(elements.buttons("Review").first, "no Review step")]
  }
}

// MARK: - Fixtures

private let names = ["Counters", "Limit", "Response"]

/// A decision whose every text fits on one line.
private func decision(
  _ number: Int, _ name: String, context: String? = nil, options: Int = 2, multiSelect: Bool = false
) -> PendingDecision {
  PendingDecision(
    number: number, header: name, question: "What about \(name)?", context: context,
    options: (1...options).map {
      .init(label: "Choice \($0)", detail: "Detail \($0)", recommended: $0 == 1)
    }, multiSelect: multiSelect)
}

private let threeSteps = names.enumerated().map { decision($0 + 1, $1) }

/// Session `a`, whose item asks `decisions`. An answer or an exchange opens the list.
private func asking(
  _ decisions: [PendingDecision] = threeSteps, answers: [DecisionAnswer] = [], exchanges: [DecisionExchange] = [],
  callouts: [Callout] = [], summary: String = "It counts retries.", ref: String = "session:1"
) -> SessionSummary {
  var s = needsItem("a")
  s.lastReply = "The full reply names the coupon table."
  s.triage = TriageItem(
    title: "Settle the rate limit", kind: .decision, summary: summary, callouts: callouts, decisions: decisions,
    source: .session, ref: ref)
  if !answers.isEmpty || !exchanges.isEmpty {
    s.decisions = DecisionList(decisions: decisions, ref: ref, answers: answers, exchanges: exchanges)
  }
  return s
}

private let everyAnswer = (1...3).map { DecisionAnswer(number: $0, labels: ["Choice 1"]) }

extension SentRequests {
  /// The requests that answer, ask, or submit. The pane also reads the reply.
  fileprivate var decisions: [(op: String, args: [String: JSON])] { value.filter { $0.op.hasPrefix("decision-") } }
}

extension InboxCard {
  fileprivate func question(_ name: String) -> [HostedElement] { reading("What about \(name)?") }

  fileprivate func waitForQuestion(_ name: String) async {
    await settle { !question(name).isEmpty }
    #expect(!question(name).isEmpty)
  }

  /// Presses a step of the strip, as a click does.
  fileprivate func goTo(_ name: String) async throws {
    let step = elements.first { $0.role == "AXButton" && $0.label.hasPrefix("\(name), step ") }
    #expect(try #require(step, "no step \(name)").press())
    await waitForQuestion(name)
  }

  fileprivate func openAskField() async throws {
    if field(StepNames.askField) == nil { try await press(StepNames.ask) }
    await settle { field(StepNames.askField) != nil }
  }
}

// MARK: - The question and the labels

@MainActor
@Suite struct StepCardText {
  @Test func theQuestionIsTheLargestText() throws {
    let card = InboxCard(asking([decision(1, "Counters", context: "Each shop has one."), decision(2, "Limit")]))
    let question = try #require(card.question("Counters").first)

    #expect(question.isHeading)
    #expect(question.isLargerThanAName)
    let others = card.elements.filter { $0.shownValue != "What about Counters?" && $0.label != "What about Counters?" }
    #expect(others.filter(\.isLargerThanAName).map { $0.shownValue ?? $0.label } == [])
  }

  /// Each of these is a whole label or text on today's card.
  @Test func noRemovedLabelShows() {
    let s = asking([decision(1, "Counters", context: "Each shop has one.")] + threeSteps.dropFirst())
    let elements = InboxCard(s).elements
    let removed = [
      "Summary", "Action", "Details", "decision", "Kind: decision", "Decision 1 of 3", "Ask about this decision",
      "More from the reply", "Skip for now", "Read full reply", "Other answer", "Settle the rate limit",
    ]

    #expect(elements.count > removed.count)
    #expect(removed.filter { !elements.reading($0).isEmpty } == [])
  }

  /// VoiceOver names a step by its name.
  @Test func noLabelNamesADecisionByItsNumber() async throws {
    let card = InboxCard(asking(exchanges: [decisionExchange("q-1", about: 1, reply: "B is slow.", pending: false)]))
    try await card.openAskField()

    let numbered = card.elements.map(\.label).filter {
      $0.range(of: "decision [0-9]", options: [.regularExpression, .caseInsensitive]) != nil
    }
    #expect(numbered == [])
  }

  @Test func theWholeSummaryShows() {
    let card = InboxCard(asking(summary: "It counts retries.\n\nThree choices are open."))

    #expect(card.shows("It counts retries."))
    #expect(card.shows("Three choices are open."))
  }

  @Test func eachQuoteOfTheSummaryHasItsOwnCopyButton() {
    let card = InboxCard(asking(summary: "> Use one counter.\n\n> Use two."))

    #expect(card.hosted.buttons(naming: DraftCopyButton.quoteLabel).count == 2)
  }

  @Test func theCardsPartsGoDownInTheOrderOfThePlan() async throws {
    let card = InboxCard(
      asking(
        [decision(1, "Counters", context: "Each shop has one.")] + threeSteps.dropFirst(),
        exchanges: [decisionExchange("q-1", about: 1, text: "Why not B?", reply: "B is slow.", pending: false)],
        callouts: [Callout(kind: .info, title: "The table is new")]))
    let notes = try #require(card.elements.first { $0.shows(StepNames.notes(1)) }?.frame)
    let step = try #require(try StepNames.steps(names, in: card.elements).first?.frame)
    let options = try (1...2).map { n in
      try #require(card.elements.first { $0.role == "AXButton" && $0.label.hasPrefix("Choice \(n)") }?.frame)
    }
    let frames =
      [
        try card.frame(of: "It counts retries."), notes, step, try card.frame(of: "What about Counters?"),
        try card.frame(of: "Each shop has one."),
      ] + options + [
        try card.fieldFrame(StepNames.typedAnswer), try card.frame(of: "B is slow."),
        try #require(card.elements.buttons(StepNames.skip("Counters")).first?.frame),
      ]

    for (upper, lower) in zip(frames, frames.dropFirst()) { #expect(upper.minY >= lower.maxY - 1) }
  }

  @Test(arguments: [(280, true), (281, false), (1_000, false)])
  func onlyALongContextWaitsForShowAll(_ length: Int, _ whole: Bool) async throws {
    let context = String(String(repeating: "Each shop has one counter. ", count: 40).prefix(length - 1)) + "."
    let card = InboxCard(asking([decision(1, "Counters", context: context), decision(2, "Limit")]))
    func height() -> CGFloat? { card.elements.first { $0.shownValue == context }?.frame?.height }
    #expect(card.elements.buttons(StepNames.showAll).isEmpty == whole)
    let before = try #require(height())

    if !whole {
      try await card.press(StepNames.showAll)
      // At this width, 281 characters can fit in the four lines.
      let grows = length == 1_000
      await settle { card.elements.buttons(StepNames.showAll).isEmpty && (!grows || (height() ?? 0) > before) }
      if grows { #expect(try #require(height()) > before) }
    }

    let frame = try #require(card.elements.first { $0.shownValue == context }?.frame)
    let text = Text(verbatim: context).font(TypeScale.summary.font)
    #expect(frame.height >= fittedSize(of: text, offered: frame.width + 1).height - 1)
  }

  @Test func theCardIsAColumnOfAtMost660PointsInTheMiddle() throws {
    let card = InboxCard(asking(), width: 1_000)
    let pane = try card.paneFrame()
    let steps = try StepNames.steps(names, in: card.elements).compactMap(\.frame)
    let skip = try #require(card.elements.buttons(StepNames.skip("Counters")).first?.frame)
    let message = try card.fieldFrame(StepNames.messageField)
    let strip = steps.dropFirst().reduce(steps[0]) { $0.union($1) }

    #expect(strip.width <= 660)
    #expect(abs(strip.midX - pane.midX) <= 1)
    for frame in [skip, message] {
      #expect(frame.minX >= pane.midX - 331)
      #expect(frame.maxX <= pane.midX + 331)
    }
  }
}

// MARK: - Notes to read first

@MainActor
@Suite struct StepCardCallouts {
  private func callouts(_ kinds: [Callout.Kind]) -> [Callout] {
    kinds.enumerated().map { Callout(kind: $1, title: "Note \($0 + 1)", body: "Read this.") }
  }

  /// A warning opens the line, because a click must not be between the user and a warning.
  @Test(
    arguments: [([.info, .decision], false), ([.warning], true), ([.info, .warning], true)]
      as [([Callout.Kind], Bool)])
  func theNotesAreBehindOneLineThatAWarningOpens(_ kinds: [Callout.Kind], _ open: Bool) {
    let card = InboxCard(asking(callouts: callouts(kinds)))

    #expect(card.elements.contains { $0.shows(StepNames.notes(kinds.count)) })
    for n in kinds.indices { #expect(card.elements.contains { $0.shows("Note \(n + 1)") } == open) }
  }

  @Test func aClickOpensTheLine() async throws {
    let card = InboxCard(asking(callouts: callouts([.info, .info])))
    let line = card.elements.first { $0.shows(StepNames.notes(2)) && $0.role != "AXStaticText" }

    #expect(try #require(line).press())
    await settle { card.elements.contains { $0.shows("Note 2") } }

    #expect(card.elements.contains { $0.shows("Note 2") })
  }

  @Test func onlyALongSummaryOfSeveralLinesStartsWithItsFirstLine() {
    let long = String(repeating: "word ", count: 70)

    #expect(CompactSummary.firstLine("First.\n\n\(long)") == "First.")
    #expect(CompactSummary.firstLine("First.\n\nSecond.") == nil)
    #expect(CompactSummary.firstLine(long) == nil)
    #expect(CompactSummary.firstLine("> First.\n\n\(long)") == nil)
  }

  @Test func aWarningThatArrivesLaterOpensTheLine() async {
    let model = appliedModel([asking(callouts: callouts([.info]))])
    let card = InboxCard(model, id: "a")
    #expect(!card.elements.contains { $0.shows("Note 1") })

    model.apply(.success([asking(callouts: callouts([.info, .warning]))]), followups: nil)
    await settle { card.elements.contains { $0.shows("Note 2") } }

    #expect(card.elements.contains { $0.shows("Note 2") })
  }

  /// The user closed the line over the first warning. Only a warning that it did not hold opens it again.
  @Test(
    arguments: [([.warning, .warning], true), ([.warning], false), ([.warning, .info], false)]
      as [([Callout.Kind], Bool)])
  func onlyANewWarningOpensTheLineThatTheUserClosed(_ later: [Callout.Kind], _ opens: Bool) async throws {
    let model = appliedModel([asking(callouts: callouts([.warning]))])
    let card = InboxCard(model, id: "a")
    func shows(_ note: Int) -> Bool { card.elements.contains { $0.shows("Note \(note)") } }
    let line = card.elements.first { $0.shows(StepNames.notes(1)) && $0.role != "AXStaticText" }
    #expect(try #require(line).press())
    await settle { !shows(1) }
    try #require(!shows(1))

    model.apply(.success([asking(callouts: callouts(later))]), followups: nil)
    await settle { card.elements.contains { $0.shows(StepNames.notes(later.count)) } && shows(1) == opens }
    await pause()

    #expect(shows(1) == opens)
  }

  @Test(
    arguments: [
      ([], ["i1"], false), ([], ["w1"], true), (["w1"], ["w1"], false), (["w1"], ["w1", "w2"], true),
      (["w1"], ["w2"], true), (["w1"], [], false), (["w1"], ["w1 new body"], true), (["i1"], ["i1", "i2"], false),
      (["w1", "w2"], ["w2", "w1"], false), (["i1"], ["i1", "w1"], true),
    ] as [([String], [String], Bool)])
  func theLineOpensForAWarningThatItDidNotHold(_ before: [String], _ now: [String], _ opens: Bool) {
    func callouts(_ names: [String]) -> [Callout] {
      names.map { name in
        let words = name.split(separator: " ", maxSplits: 1).map(String.init)
        return Callout(
          kind: name.hasPrefix("w") ? .warning : .info, title: words[0], body: words.count > 1 ? words[1] : "")
      }
    }

    #expect(CalloutGroup.addsWarning(callouts(now), to: callouts(before)) == opens)
  }

  @Test func aCardWithoutCalloutsHasNoLine() {
    #expect(!InboxCard(asking()).elements.contains { $0.shows("to read first") })
  }
}

// MARK: - The named steps

@MainActor
@Suite struct StepCardSteps {
  @Test(
    arguments: [
      (nil, "unanswered"), (DecisionAnswer(number: 2, labels: ["Choice 1"]), "answered"),
      (DecisionAnswer(number: 2, text: "Neither"), "answered"), (DecisionAnswer(number: 2, skip: true), "skipped"),
    ] as [(answer: DecisionAnswer?, state: String)], [nil, false, true] as [Bool?])
  func aStepsLabelSaysItsPlaceItsStateAndItsQuestion(
    _ row: (answer: DecisionAnswer?, state: String), _ questionPending: Bool?
  ) throws {
    let exchanges = questionPending.map {
      [decisionExchange("q-1", about: 2, reply: $0 ? nil : "B is slow.", pending: $0)]
    }
    let card = InboxCard(asking(answers: row.answer.map { [$0] } ?? [], exchanges: exchanges ?? []))

    let suffix =
      switch questionPending {
      case nil: ""
      case false?: ", you asked about it"
      case true?: ", the session is answering your question"
      }
    // Review is the fourth step.
    #expect(try StepNames.steps(names, in: card.elements)[1].label == "Limit, step 2 of 4, \(row.state)\(suffix)")
  }

  @Test func onlyTheCurrentStepIsSelected() async throws {
    let card = InboxCard(asking())
    func selected() throws -> [Bool] { try StepNames.steps(names, in: card.elements).map(\.isSelected) }
    #expect(try selected() == [true, false, false, false])

    try await card.goTo("Limit")
    #expect(try selected() == [false, true, false, false])

    #expect(try #require(try StepNames.steps(names, in: card.elements).last).press())
    await settle { card.question("Limit").isEmpty }
    #expect(try selected() == [false, false, false, true])
  }

  /// The submitted message and `sb decide` use the decision's own number, and not its position.
  @Test func numbersThatSkipAValueShowAsTheReplyGaveThem() async throws {
    let decisions = zip([2, 5, 9], names).map { decision($0, $1) }
    #expect(decisions.map(StepNames.title) == ["2. Counters", "5. Limit", "9. Response"])
    let (model, sent) = recordingModel([asking(decisions)])
    let card = InboxCard(model, id: "a")

    try await card.goTo("Limit")
    try await card.press("Choice 2")
    await sent.wait(for: "decision-answer")

    #expect(sent.decisions.first?.args["number"] == 5)
  }

  /// A step is at least 100 pt wide with 8 pt between two steps, and steps that fit in one row stay in it.
  @Test(
    arguments: [
      (2, 104), (2, 292), (2, 660), (4, 292), (4, 340), (4, 644), (4, 660), (11, 104), (11, 292), (11, 340), (11, 644),
      (11, 660),
    ] as [(Int, CGFloat)])
  func theStripsColumnsFitItsWidth(_ count: Int, _ width: CGFloat) {
    let columns = StepNames.columns(count, width: width)
    func needs(_ columns: Int) -> CGFloat { CGFloat(columns) * 100 + CGFloat(columns - 1) * 8 }

    #expect((1...count).contains(columns))
    #expect(needs(columns) <= width)
    if needs(count) <= width { #expect(columns == count) } else { #expect(needs(columns + 1) > width) }
  }

  /// A list has at least two decisions, so its strip has at least three steps.
  @Test(arguments: [2, 3, 10], [340, 644, 660] as [CGFloat])
  func theStepsAreEqualColumnsInsideThePane(_ count: Int, _ width: CGFloat) throws {
    let names = (1...count).map { "Response header no. \($0)" }
    let card = InboxCard(asking(names.enumerated().map { decision($0 + 1, $1) }), width: width)
    let pane = try card.paneFrame()
    let frames = try StepNames.steps(names, in: card.elements).compactMap(\.frame)

    #expect(frames.count == count + 1)
    for (i, frame) in frames.enumerated() {
      #expect(pane.insetBy(dx: -1, dy: -1).contains(frame))
      #expect(abs(frame.width - frames[0].width) <= 1)
      #expect(frame.width >= 103.5)
      for other in frames.dropFirst(i + 1) {
        #expect(!frame.insetBy(dx: 1, dy: 1).intersects(other.insetBy(dx: 1, dy: 1)))
      }
    }
  }
}

// MARK: - The footer

@MainActor
@Suite struct StepCardFooter {
  @Test(arguments: [340, 660] as [CGFloat])
  func everyButtonIsInsideThePane(_ width: CGFloat) throws {
    let card = InboxCard(asking(), width: width)
    let pane = try card.paneFrame()
    let frames = try [StepNames.skip("Counters"), StepNames.ask, "Back", "Next"].map { label in
      try #require(card.elements.buttons(label).last?.frame, "no button \(label)")
    }

    for (i, frame) in frames.enumerated() {
      #expect(pane.insetBy(dx: -1, dy: -1).contains(frame))
      for other in frames.dropFirst(i + 1) { #expect(!frame.insetBy(dx: 1, dy: 1).intersects(other)) }
    }
  }

  @Test func nextAndBackMoveThroughTheSteps() async throws {
    let card = InboxCard(asking())

    try await card.press("Next")
    await card.waitForQuestion("Limit")
    try await card.press("Next")
    await card.waitForQuestion("Response")
    try await card.press("Back")
    await card.waitForQuestion("Limit")
  }

  @Test func reviewHasNeitherSkipNorAsk() async throws {
    let card = InboxCard(asking())

    #expect(try #require(card.elements.buttons("Review").first).press())
    await settle { card.question("Counters").isEmpty }

    #expect(card.elements.buttons(StepNames.ask).isEmpty)
    #expect(!card.elements.contains { $0.role == "AXButton" && $0.label.hasPrefix(StepNames.skip) })
    #expect(!card.elements.buttons("Back").isEmpty)
    #expect(card.elements.contains { $0.label == "Submit the answers" })
  }
}

// MARK: - Every action's request and key

@MainActor
@Suite struct StepCardActions {
  @Test(
    arguments: [
      ("Choice 1, recommended", "options", ["1"]), ("Choice 2", "options", ["2"]), ("Skip Counters", "skip", true),
    ] as [(String, String, JSON)])
  func aClickSendsTheSameAnswerAsBefore(_ button: String, _ key: String, _ value: JSON) async throws {
    let (model, sent) = recordingModel([asking()])

    try await InboxCard(model, id: "a").press(button)
    await sent.wait(for: "decision-answer")

    #expect(sent.decisions.map(\.op) == ["decision-answer"])
    #expect(sent.decisions.first?.args == ["session": "a", "ref": "session:1", "number": 1, key: value])
  }

  @Test func aTickAddsToTheTicksOfAMultiSelectDecision() async throws {
    let decisions = [decision(1, "Counters", options: 3, multiSelect: true), decision(2, "Limit")]
    let (model, sent) = recordingModel([
      asking(decisions, answers: [DecisionAnswer(number: 1, labels: ["Choice 3"])])
    ])
    model.setDecisionStep(.decision(1), session: "a", ref: "session:1")
    let card = InboxCard(model, id: "a")
    #expect(card.elements.buttons("Choice 3").first?.isSelected == true)

    try await card.press("Choice 2")
    await sent.wait(for: "decision-answer")

    #expect(sent.decisions.first?.args["options"] == ["2", "3"])
  }

  /// The buttons are off while a question waits for its answer, so only a key reaches these checks.
  @Test func aPendingQuestionStopsEveryAction() async throws {
    let s = asking(answers: everyAnswer, exchanges: [decisionExchange("q-1", about: 1, pending: true)])
    let (model, sent) = recordingModel([s])
    let list = try #require(s.stepList)
    // Submit also does nothing without a message.
    try #require(list.message != nil)
    let actions = DecisionActions(model: model, session: "a", list: list, step: .constant(.decision(1)))

    actions.pick(2)
    actions.skip()
    actions.submit { Issue.record("Submit asked about a stale list") }
    await pause()

    #expect(sent.decisions.isEmpty)
  }

  /// The typed answer has the number after the last option. Its digit only gives the field the focus.
  @Test(arguments: 2...5)
  func theDigitAfterTheLastOptionGoesToTheTypedAnswer(_ options: Int) {
    func action(_ key: Int, onReview: Bool = false, focus: DecisionFocus? = .steps) -> DecisionKeyAction? {
      DecisionSteps.keyAction(
        KeyEquivalent(Character(String(key))), modifiers: [], onReview: onReview, options: options, focus: focus)
    }

    for n in 1...options { #expect(action(n) == .pick(n)) }
    #expect(action(options + 1) == .focusOther)
    #expect(action(options + 2) == nil)
    #expect(action(0) == nil)
    #expect(action(options + 1, onReview: true) == nil)
    for field in [DecisionFocus.other, .ask(ref: "session:1", decision: 1)] {
      #expect(action(options + 1, focus: field) == nil)
    }
  }

  @Test(
    arguments: [
      ("]", .next), ("[", .previous), ("r", .review), ("o", .focusOther), ("s", .skip), ("a", .focusAsk),
      ("/", .focusAsk),
    ] as [(KeyEquivalent, DecisionKeyAction)])
  func everyOtherKeyKeepsItsAction(_ key: KeyEquivalent, _ action: DecisionKeyAction) {
    #expect(DecisionSteps.keyAction(key, modifiers: [], onReview: false, options: 2, focus: .steps) == action)
  }
}

// MARK: - Review and the banner

@MainActor
@Suite struct StepCardReview {
  private func review(_ s: SessionSummary) -> (InboxCard, SentRequests) {
    let (model, sent) = recordingModel([s])
    model.setDecisionStep(.review, session: "a", ref: "session:1")
    return (InboxCard(model, id: "a"), sent)
  }

  /// The buttons that the user presses in turn, and the one request that follows.
  @Test(
    arguments: [
      (["Submit the answers"], "decision-submit", [:], false),
      (["Submit the answers", "Cancel"], nil, [:], true),
      (["Submit the answers", "Send Anyway"], "decision-submit", ["stale": true], true),
      (["Discard answers", "Cancel"], nil, [:], false),
      (["Discard answers", "Discard Answers"], "decision-discard", [:], false),
      (["Answer the new ones…", "Discard Answers"], "decision-discard", [:], false),
    ] as [([String], String?, [String: JSON], Bool)])
  func eachButtonSendsTheSameRequestAsBefore(
    _ buttons: [String], _ op: String?, _ args: [String: JSON], stale: Bool
  ) async throws {
    var s = asking(answers: everyAnswer)
    s.decisions?.stale = stale
    s.decisions?.newer = [decision(1, "Window"), decision(2, "Burst")]
    let (card, sent) = review(s)

    for button in buttons {
      await settle { !card.elements.buttons(button).isEmpty }
      try await card.press(button)
    }
    if let op { await sent.wait(for: op) } else { await pause() }

    #expect(sent.decisions.map(\.op) == (op.map { [$0] } ?? []))
    if op != nil { #expect(sent.decisions.first?.args == args.merging(["session": "a"]) { a, _ in a }) }
  }

  @Test func finishTheseFirstTakesTheBannerAway() async throws {
    var s = asking(answers: everyAnswer)
    s.decisions?.newer = [decision(1, "Window"), decision(2, "Burst")]
    let (card, _) = review(s)

    try await card.press("Finish these first")
    await settle { card.elements.buttons("Finish these first").isEmpty }

    #expect(card.elements.buttons("Finish these first").isEmpty)
  }

  @Test func theRecommendationAnswersOnlyTheUnansweredDecisions() async throws {
    let (card, sent) = review(asking(answers: [DecisionAnswer(number: 1, labels: ["Choice 2"])]))

    try await card.press("Use the recommendation for 2 unanswered decisions")
    await settle { sent.decisions.count == 2 }

    #expect(sent.decisions.map { $0.args["number"] } == [2, 3])
    #expect(sent.decisions.allSatisfy { $0.op == "decision-answer" && $0.args["options"] == ["1"] })
  }

  @Test func editGoesBackToItsDecision() async throws {
    let (card, _) = review(asking(answers: everyAnswer))

    try await card.press(StepNames.edit("Limit"))

    await card.waitForQuestion("Limit")
  }

  @Test func answersThatMayBeLostCanBeSentAgain() async throws {
    var s = asking()
    s.decisionsSent = true
    s.decisionsDelivery = .unknown
    let (model, sent) = recordingModel([s])

    try await InboxCard(model, id: "a").press("Send the answers again")
    await sent.wait(for: "decision-resend")

    #expect(sent.decisions.map(\.op) == ["decision-resend"])
  }

  /// The typed answer is the last option, so Acknowledge comes after it.
  @Test func acknowledgeComesAfterTheTypedAnswer() async throws {
    let (model, sent) = recordingModel([asking()])
    let card = InboxCard(model, id: "a")
    let acknowledge = try #require(card.elements.buttons("Acknowledge").first?.frame)
    #expect(try card.fieldFrame(StepNames.typedAnswer).minY >= acknowledge.maxY - 1)

    try await card.press("Acknowledge")
    await sent.wait(for: "ack")

    #expect(sent.value.first { $0.op == "ack" }?.args == ["session": "a"])
  }
}

// MARK: - The typed answer

@MainActor
@Suite struct StepCardTypedAnswer {
  @Test func theAnswerButtonAppearsWithTheTextAndSendsIt() async throws {
    let (model, sent) = recordingModel([asking()])
    let card = InboxCard(model, id: "a")
    #expect(card.elements.buttons(StepNames.answer("Counters")).isEmpty)
    #expect(!card.shows(StepNames.pressReturn))

    try card.type(" Neither ", into: StepNames.typedAnswer)
    await settle { card.shows(StepNames.pressReturn) }
    #expect(card.shows(StepNames.pressReturn))
    try await card.press(StepNames.answer("Counters"))
    await sent.wait(for: "decision-answer")
    await settle { card.field(StepNames.typedAnswer)?.stringValue == "" }

    #expect(sent.decisions.map(\.args) == [["session": "a", "ref": "session:1", "number": 1, "text": "Neither"]])
    #expect(card.field(StepNames.typedAnswer)?.stringValue == "")
  }

  @Test func theRowShowsTheAnswerThatSbdHolds() {
    let model = appliedModel([asking(answers: [DecisionAnswer(number: 1, text: "Neither")])])
    model.setDecisionStep(.decision(1), session: "a", ref: "session:1")

    #expect(InboxCard(model, id: "a").elements.contains { $0.shows("Your answer: Neither") })
  }

  @Test(
    arguments: [
      (nil, "", []), (nil, "Monthly", ["Press Return to use this answer"]), ("Weekly", "", ["Your answer: Weekly"]),
      ("Weekly", "  ", ["Your answer: Weekly"]),
      ("Weekly", "Monthly", ["Your answer: Weekly", "Press Return to use the typed text instead"]),
    ] as [(String?, String, [String])])
  func theRowNamesTheAnswerThatSbdHoldsAndWhatReturnDoes(_ answered: String?, _ text: String, _ notes: [String]) {
    #expect(OtherAnswer.notes(answered: answered, text: text) == notes)
  }

  /// Next and Submit use the answer that sbd holds, so it stays on the row while other text is unsent.
  @Test func unsentTextLeavesTheAnswerThatSbdHoldsOnTheRow() async throws {
    let model = appliedModel([asking(answers: [DecisionAnswer(number: 1, text: "Weekly")])])
    model.setDecisionStep(.decision(1), session: "a", ref: "session:1")
    let card = InboxCard(model, id: "a")

    try card.type("Monthly", into: StepNames.typedAnswer)
    await settle { card.shows(OtherAnswer.pressReturnToReplace) }

    #expect(card.shows("Your answer: Weekly"))
    #expect(card.shows(OtherAnswer.pressReturnToReplace))
    #expect(!card.shows(StepNames.pressReturn))
  }

  /// Leftover text could replace an option that the user picked, so only Return and Answer send it.
  @Test(arguments: ["Next", "step", "Submit"])
  func anythingElseLeavesTheTextUnsent(_ action: String) async throws {
    let s = asking(answers: everyAnswer)
    let (model, sent) = recordingModel([s])
    model.setDecisionStep(.decision(1), session: "a", ref: "session:1")
    let card = InboxCard(model, id: "a")
    try card.type("Neither", into: StepNames.typedAnswer)

    switch action {
    case "Next": try await card.press("Next")
    case "step": try await card.goTo("Response")
    default:
      #expect(try #require(card.elements.buttons("Review").first).press())
      await settle { card.question("Counters").isEmpty }
      try await card.press("Submit the answers")
      await sent.wait(for: "decision-submit")
    }
    await pause()

    #expect(sent.decisions.map(\.op) == (action == "Submit" ? ["decision-submit"] : []))
    #expect(model.otherAnswerDraft(session: "a", ref: "session:1", decision: 1).text == "Neither")
  }
}

// MARK: - The ask field

@MainActor
@Suite struct StepCardAsk {
  @Test func theAskFieldTakesThePlaceOfTheMessageFieldUntilItCloses() async throws {
    let card = InboxCard(asking())
    #expect(card.field(StepNames.askField) == nil)
    #expect(card.field(StepNames.messageField) != nil)

    try await card.openAskField()
    await settle { card.field(StepNames.messageField) == nil }
    #expect(card.field(StepNames.askField) != nil)
    #expect(card.field(StepNames.messageField) == nil)

    try await card.press(StepNames.closeAsk)
    await settle { card.field(StepNames.messageField) != nil }
    #expect(card.field(StepNames.askField) == nil)
    #expect(card.field(StepNames.messageField) != nil)
  }

  /// These sessions show a button, or nothing, where the message field would be.
  @Test(arguments: ["unfinished resume", "docket row", "unstarted follow-up"])
  func aSessionWithoutAMessageFieldStillHasTheAskField(_ kind: String) async throws {
    var s = asking()
    switch kind {
    case "unfinished resume": s.resumeUnfinished = true
    case "docket row": s.cwd = ""
    default: s.followup = Followup(prompt: "p")
    }
    let card = InboxCard(s)
    try #require(card.field(StepNames.messageField) == nil)

    try await card.openAskField()

    #expect(card.field(StepNames.askField) != nil)
  }

  @Test func anAcceptedQuestionClosesTheFieldAndShowsThatClaudeAnswers() async throws {
    let (model, sent) = recordingModel([asking()])
    let card = InboxCard(model, id: "a")
    try await card.openAskField()
    try card.type("Why not B?", into: StepNames.askField)

    try await card.press(StepNames.askSession("Counters"))
    await sent.wait(for: "decision-ask")
    await settle { card.field(StepNames.askField) == nil }
    #expect(
      sent.decisions.map(\.args) == [["session": "a", "ref": "session:1", "number": 1, "text": "Why not B?"]])
    #expect(card.field(StepNames.askField) == nil)

    let waiting = asking(exchanges: [decisionExchange("q-1", about: 1, text: "Why not B?", pending: true)])
    model.apply(.success([waiting]), followups: nil)
    await settle { card.shows("Claude is answering…") }
    #expect(card.shows("Claude is answering…"))

    // The user can type the next question, and can't send it yet.
    try await card.openAskField()
    try card.type("And C?", into: StepNames.askField)
    #expect(card.elements.buttons(StepNames.askSession("Counters")).first?.isEnabled == false)
  }

  @Test func theFieldIsOpenOnlyForItsOwnDecision() async throws {
    let card = InboxCard(asking())
    try await card.openAskField()

    try await card.goTo("Limit")
    #expect(card.field(StepNames.askField) == nil)

    try await card.goTo("Counters")
    await settle { card.field(StepNames.askField) != nil }
    #expect(card.field(StepNames.askField) != nil)
  }

  @Test func aFieldThatClosedOverTextMarksItsButton() async throws {
    let model = appliedModel([asking()])
    model.askDraft(session: "a", ref: "session:1", decision: 1).text = "Why not B?"
    let card = InboxCard(model, id: "a")
    #expect(card.field(StepNames.askField)?.stringValue == "Why not B?")

    try await card.press(StepNames.closeAsk)
    await settle { card.field(StepNames.askField) == nil }

    #expect(card.field(StepNames.askField) == nil)
    #expect(card.elements.contains { $0.role == "AXButton" && $0.shows(StepNames.unsentQuestion) })
  }
}

// MARK: - Risk 3: unsent text

/// What happens between the typing and the next look at the field.
enum UnsentTextPath: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case stepChange, itemChange, restart, refusedSend, listThatComesBack, askFieldClosedAndOpened
}

/// The two fields of a decision that hold unsent text.
enum UnsentField: String, CaseIterable, CustomTestStringConvertible, Sendable {
  case typedAnswer, ask

  var op: String { self == .typedAnswer ? "decision-answer" : "decision-ask" }
}

@MainActor
@Suite struct StepCardUnsentText {
  private func placeholder(_ field: UnsentField) -> String {
    field == .typedAnswer ? StepNames.typedAnswer : StepNames.askField
  }

  private func draft(_ field: UnsentField, _ model: BoardModel) -> String {
    switch field {
    case .typedAnswer: model.otherAnswerDraft(session: "a", ref: "session:1", decision: 1).text
    case .ask: model.askDraft(session: "a", ref: "session:1", decision: 1).text
    }
  }

  /// The text is in its own field again after each path, was never sent, and never reached the other field.
  @Test(arguments: UnsentField.allCases, UnsentTextPath.allCases)
  func theTextStaysInItsOwnField(_ field: UnsentField, _ path: UnsentTextPath) async throws {
    let folder = try tempFolder()
    defer { try? FileManager.default.removeItem(atPath: folder) }
    // An open list comes back after another item leads.
    let s = asking(answers: [DecisionAnswer(number: 2, skip: true)])
    var model = launched(folder, s)
    let sent = SentRequests()
    model.send = { op, args in
      sent.append(op, args)
      throw Refusal(description: "the list changed")
    }
    if path == .itemChange {
      model.apply(.success([s, needsItem("b")]), followups: nil)
      model.inboxFocus = "a"
    }
    // The pane follows the Inbox's focus, as the Inbox does.
    var card = InboxCard(model)
    if field == .ask { try await card.openAskField() }
    try card.type("Why not B?", into: placeholder(field))

    switch path {
    case .stepChange:
      try await card.goTo("Limit")
      try await card.goTo("Counters")
    case .itemChange:
      model.inboxFocus = "b"
      await settle { card.field(placeholder(field)) == nil && card.question("Counters").isEmpty }
      try #require(card.field(placeholder(field)) == nil && card.question("Counters").isEmpty)
      model.inboxFocus = "a"
      await card.waitForQuestion("Counters")
    case .restart:
      await settle {
        (try? String(contentsOfFile: "\(folder)/drafts.json", encoding: .utf8))?.contains("Why not B?") == true
      }
      model = launched(folder, s)
      card = InboxCard(model)
    case .refusedSend:
      try await card.press(
        field == .ask ? StepNames.askSession("Counters") : StepNames.answer("Counters"))
      await settle { model.decisionErrors["a"] != nil }
      #expect(model.decisionErrors["a"] == "the list changed")
    case .listThatComesBack:
      model.apply(.success([try carded(s, kind: .permission)]), followups: nil)
      // Kept text names the question, so the strip tells whether the steps show.
      func steps() -> Bool { card.elements.contains { $0.label.hasPrefix("Counters, step ") } }
      await settle { !steps() }
      try #require(!steps())
      model.apply(.success([s]), followups: nil)
      await card.waitForQuestion("Counters")
    case .askFieldClosedAndOpened:
      try await card.openAskField()
      try await card.press(StepNames.closeAsk)
      await settle { card.field(StepNames.askField) == nil }
      try await card.openAskField()
    }
    await settle { card.field(placeholder(field))?.stringValue == "Why not B?" }

    #expect(card.field(placeholder(field))?.stringValue == "Why not B?")
    #expect(draft(field, model) == "Why not B?")
    let other: UnsentField = field == .ask ? .typedAnswer : .ask
    #expect(draft(other, model).isEmpty)
    #expect(model.inboxDraft(for: s).text.isEmpty)
    #expect(sent.decisions.map(\.op) == (path == .refusedSend ? [field.op] : []))
  }

  /// A later list's decision with the same number asks something else.
  @Test(arguments: UnsentField.allCases)
  func aNewListsFieldStartsEmpty(_ field: UnsentField) async throws {
    let model = appliedModel([asking()])
    let card = InboxCard(model, id: "a")
    if field == .ask { try await card.openAskField() }
    try card.type("Why not B?", into: placeholder(field))

    model.apply(.success([asking(ref: "session:2")]), followups: nil)
    if field == .ask {
      await settle { card.field(StepNames.askField) == nil }
      #expect(card.field(StepNames.askField) == nil)
    } else {
      await settle { card.field(StepNames.typedAnswer)?.stringValue == "" }
      #expect(card.field(StepNames.typedAnswer)?.stringValue == "")
    }

    #expect(draft(field, model) == "Why not B?")
  }
}

import Foundation
import Testing

@testable import SwitchboardCore

// MARK: Fixtures

/// A PR #42 whose Depot run failed on its head commit outside Trunk's queue.
private func depotPR() -> PullRequest {
  withDepot(samplePR(checks: "PENDING"), sampleDepot(["Django Tests Pass on Depot", "Lint"]))
}

/// A session whose turn ended with `reply`, after which the poller read the failed Depot run.
private func depotFacts(_ reply: String) throws -> SessionFacts {
  try prFacts(depotPR(), reply: reply)
}

private func depotVerdict(_ f: SessionFacts, session s: Session = session()) throws -> Verdict {
  let v = Attention.evaluate(s, f, now: 10)
  try #require(v.reason.hasPrefix("fix Depot CI on #42"), "the fixture gave \(v.state): \(v.reason)")
  return v
}

/// The Depot CI rule's verdict for a session whose reply asks nothing.
private func depotRule() throws -> Verdict {
  try depotVerdict(try depotFacts(asksNothing))
}

/// The item that sbd builds for a work session whose last reply is `reply` beside the failed Depot run, with the
/// session's verdict.
private func depotItem(_ reply: String) throws -> (item: TriageItem, verdict: Verdict) {
  let f = try depotFacts(reply)
  let v = Attention.evaluate(session(), f, now: 10)
  return (try #require(Triage.item(f, v, kind: .work)), v)
}

/// The item that the turn gives for `reply` beside the failed Depot run.
private func depotTurnItem(_ reply: String) throws -> TriageItem {
  let (built, _) = try depotItem(reply)
  try #require(fromTurn(built), "the item came from \(built.source)")
  return built
}

/// The question or offer that `Attention.classify` finds in the reply.
private func classified(_ reply: String) -> String? {
  switch Attention.classify(reply) {
  case .question(let q): q
  case .offer(let o): o
  case .other: nil
  }
}

/// Whether the item comes from the turn: the model's summary of it, or the fallback.
private func fromTurn(_ item: TriageItem) -> Bool { item.source == .summary || item.source == .fallback }

/// Whether the item offers the Yes or No that answers an offer.
private func hasAnswers(_ item: TriageItem) -> Bool {
  item.options.contains { $0.action == .send && Triage.offerAnswers.contains($0.message ?? "") }
}

/// The fallback's Yes and No. Neither is the main option, because the offer can be a delete.
private let yes = TriageOption(label: "Yes", action: .send, message: "Yes")
private let no = TriageOption(label: "No", action: .send, message: "No")

/// The rule's options as `addHolds` appends them beside the reply's ask.
private func appendedByRule(_ options: [TriageOption]) -> [TriageOption] {
  options.map { option in
    var option = option
    option.recommended = false
    option.byRule = true
    return option
  }
}

private let yesNoOffer = "I pushed the fix.\n\nWant me to push the tag too?"
private let choiceOffer = "I fixed it.\n\nShould I push now or wait for CI?"
private let nextStep = "Done. Tests pass.\n\nNext, I'll update the docs."
private let yesNoLikeQuestion = "I checked.\n\nIs the staging deploy done?"
private let asksNothing = "I fixed the test. It passes."

/// A reply of exactly `count` characters whose last paragraph is `tail`.
private func sizedReply(characters count: Int, ending tail: String) -> String {
  let end = "\n\n" + tail
  return String(repeating: "a", count: count - end.count) + end
}

/// A reply of exactly `count` lines, none blank, whose last line is `last`.
private func sizedReply(lines count: Int, ending last: String) -> String {
  ((1..<count).map { "Line \($0)." } + [last]).joined(separator: "\n")
}

private func sourced(_ source: TriageSource, decisions: [PendingDecision] = []) -> TriageItem {
  TriageItem(title: "Pick a database", kind: .info, summary: "It did the work.", decisions: decisions, source: source)
}

private let decision = PendingDecision(
  number: 1, header: "Name", question: "Hub or Switchboard?",
  options: [PendingDecision.Option(label: "Hub"), PendingDecision.Option(label: "Switchboard", recommended: true)])

// MARK: Short reply limits

@Suite struct TriageReplyLimits {
  @Test func aShortReplyHasAtMostTwelveHundredCharactersAndTwentyLines() {
    #expect(Triage.wholeReplyCharacters == 1_200)
    #expect(Triage.wholeReplyLines == 20)
  }
}

// MARK: Triage.replyPresentation

@Suite struct TriageReplyPresentation {
  static let modelSources: [TriageSource] = [.summary, .fallback]

  @Test(arguments: modelSources)
  func aShortReplyReplacesTheSummary(_ source: TriageSource) {
    let p = Triage.replyPresentation(item: sourced(source), reply: asksNothing, listOpen: false)

    #expect(p == .replacesSummary)
  }

  @Test(arguments: modelSources)
  func aShortReplyThatAsksStillReplacesTheSummary(_ source: TriageSource) {
    let p = Triage.replyPresentation(item: sourced(source), reply: yesNoOffer, listOpen: false)

    #expect(p == .replacesSummary)
  }

  @Test(arguments: modelSources)
  func aReplyOfExactlyTheCharacterLimitReplacesTheSummary(_ source: TriageSource) throws {
    let text = sizedReply(characters: Triage.wholeReplyCharacters, ending: "Done.")
    try #require(text.count == 1_200)

    let p = Triage.replyPresentation(item: sourced(source), reply: text, listOpen: false)

    #expect(p == .replacesSummary)
  }

  @Test(arguments: modelSources)
  func aReplyOneCharacterOverTheLimitIsCollapsed(_ source: TriageSource) throws {
    let text = sizedReply(characters: Triage.wholeReplyCharacters + 1, ending: "Done.")
    try #require(text.count == 1_201)

    let p = Triage.replyPresentation(item: sourced(source), reply: text, listOpen: false)

    #expect(p == .collapsed)
  }

  @Test(arguments: modelSources)
  func aReplyOfExactlyTheLineLimitReplacesTheSummary(_ source: TriageSource) throws {
    let text = sizedReply(lines: Triage.wholeReplyLines, ending: "Done.")
    try #require(text.components(separatedBy: "\n").count == 20)

    let p = Triage.replyPresentation(item: sourced(source), reply: text, listOpen: false)

    #expect(p == .replacesSummary)
  }

  @Test(arguments: modelSources)
  func aReplyOneLineOverTheLimitIsCollapsed(_ source: TriageSource) throws {
    let text = sizedReply(lines: Triage.wholeReplyLines + 1, ending: "Done.")
    try #require(text.components(separatedBy: "\n").count == 21)
    try #require(text.count < Triage.wholeReplyCharacters)

    let p = Triage.replyPresentation(item: sourced(source), reply: text, listOpen: false)

    #expect(p == .collapsed)
  }

  /// The limits apply after trimming, so whitespace around a reply at the limit doesn't make it long.
  @Test func aReplyAtTheCharacterLimitWithSurroundingWhitespaceIsShort() {
    let text = "  \n" + sizedReply(characters: Triage.wholeReplyCharacters, ending: "Done.") + "\n\n  \n"

    let p = Triage.replyPresentation(item: sourced(.summary), reply: text, listOpen: false)

    #expect(p == .replacesSummary)
  }

  @Test func aReplyAtTheLineLimitWithTrailingBlankLinesIsShort() {
    let text = "\n" + sizedReply(lines: Triage.wholeReplyLines, ending: "Done.") + "\n\n\n"

    let p = Triage.replyPresentation(item: sourced(.summary), reply: text, listOpen: false)

    #expect(p == .replacesSummary)
  }

  @Test(
    arguments: [TriageSource.summary, .fallback, .session, .rule, .card, .report], ["", "   ", "  \n\t\n "])
  func anEmptyOrBlankReplyShowsNothing(_ source: TriageSource, _ text: String) {
    let p = Triage.replyPresentation(item: sourced(source), reply: text, listOpen: false)

    #expect(p == .none)
  }

  @Test(arguments: modelSources)
  func aShortReplyWhileADecisionListIsOpenIsCollapsed(_ source: TriageSource) {
    let p = Triage.replyPresentation(item: sourced(source), reply: asksNothing, listOpen: true)

    #expect(p == .collapsed)
  }

  @Test(arguments: modelSources)
  func aShortReplyOnAnItemWithDecisionsIsCollapsed(_ source: TriageSource) {
    let p = Triage.replyPresentation(item: sourced(source, decisions: [decision]), reply: asksNothing, listOpen: false)

    #expect(p == .collapsed)
  }

  /// A card that the session wrote on purpose keeps its summary, whatever the reply's length.
  @Test(arguments: [asksNothing, yesNoOffer, sizedReply(characters: 1_201, ending: "Done.")])
  func aSessionCardCollapsesTheReply(_ text: String) {
    let p = Triage.replyPresentation(item: sourced(.session), reply: text, listOpen: false)

    #expect(p == .collapsed)
  }

  /// A rule item's reply asks nothing, or an earlier turn wrote it, so the reply stays in Details.
  @Test(arguments: [
    asksNothing, yesNoOffer, proseQuestion, choiceOffer, sizedReply(characters: 1_201, ending: "Want me to push?"),
    sizedReply(lines: 21, ending: "Done."),
  ])
  func aRuleItemShowsNoReply(_ text: String) {
    let p = Triage.replyPresentation(item: sourced(.rule), reply: text, listOpen: false)

    #expect(p == .none)
  }

  /// A rule item with a warning callout from another rule still shows no reply.
  @Test(arguments: [yesNoOffer, proseQuestion])
  func aRuleItemWithCalloutsShowsNoReply(_ text: String) {
    var item = sourced(.rule)
    item.callouts = [Callout(kind: .warning, title: "Depot CI failed on #42", body: "Lint")]

    let p = Triage.replyPresentation(item: item, reply: text, listOpen: false)

    #expect(p == .none)
  }

  @Test(
    arguments: [TriageSource.card, .report],
    [asksNothing, yesNoOffer, proseQuestion, sizedReply(characters: 1_201, ending: "Done.")])
  func cardsAndReportsShowNoReply(_ source: TriageSource, _ text: String) {
    let p = Triage.replyPresentation(item: sourced(source), reply: text, listOpen: false)

    #expect(p == .none)
  }

  /// The issue comment's case: the item beside the Depot run comes from the turn, so the short reply that asks to
  /// queue the PR replaces its summary.
  @Test func theItemBesideTheDepotRunWithTheFixtureReplyShowsTheReply() throws {
    let text = try replyFixture("rule-hides-question")
    try #require(text.trimmingCharacters(in: .whitespacesAndNewlines).count <= Triage.wholeReplyCharacters)
    let built = try depotTurnItem(text)

    let p = Triage.replyPresentation(item: built, reply: text, listOpen: false)

    #expect(p == .replacesSummary)
  }
}

// MARK: Triage.replyAsk

@Suite struct TriageReplyAsk {
  @Test func aQuestionReplyGivesItsQuestion() {
    #expect(Triage.replyAsk(proseQuestion) == "Which database should I use, Postgres or SQLite?")
  }

  @Test func anOfferReplyGivesItsOffer() throws {
    #expect(Triage.replyAsk(try replyFixture("offer-delete-branch")) == "Do you want me to delete it?")
  }

  @Test func theRuleHidesQuestionFixtureGivesItsLastQuestion() throws {
    let ask = try #require(Triage.replyAsk(try replyFixture("rule-hides-question")))

    #expect(ask.hasPrefix("Do you want me to watch CI and queue it with"))
    #expect(ask.hasSuffix("once it's green?"))
  }

  @Test(arguments: ["", "   ", "\n\n", asksNothing, "Pushed."])
  func aReplyThatAsksNothingGivesNil(_ text: String) {
    #expect(Triage.replyAsk(text) == nil)
  }

  @Test(arguments: TriageReplyParity.replies)
  func replyAskIsWhatClassifyFinds(_ text: String) {
    #expect(Triage.replyAsk(text) == classified(text))
  }
}

// MARK: The item comes from the turn when the reply asks

@Suite struct TriageReplyLeads {
  static let asks = [yesNoOffer, proseQuestion, choiceOffer, nextStep, yesNoLikeQuestion]

  /// The item that the same reply gives without a PR.
  func replyOnly(_ text: String) throws -> TriageItem {
    try #require(item(facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, text)])))
  }

  @Test(arguments: asks)
  func theItemBesideTheDepotRunComesFromTheTurn(_ text: String) throws {
    let f = try depotFacts(text)

    let built = try #require(Triage.item(f, Attention.evaluate(session(), f, now: 10), kind: .work))

    #expect(fromTurn(built))
    #expect(built.ref == "stop:\(f.lastStop)")
  }

  @Test(arguments: asks)
  func theTitleAndKindAreTheTurns(_ text: String) throws {
    let built = try depotTurnItem(text)
    let alone = try replyOnly(text)

    #expect(built.title == alone.title)
    #expect(built.kind == alone.kind)
  }

  @Test func theFixtureOfferIsAnApproval() throws {
    #expect(try depotTurnItem(try replyFixture("rule-hides-question")).kind == .approval)
  }

  @Test func aQuestionIsAQuestion() throws {
    #expect(try depotTurnItem(proseQuestion).kind == .question)
  }

  @Test(arguments: asks)
  func oneWarningCalloutCarriesTheRun(_ text: String) throws {
    let rule = try depotRule()

    let built = try depotTurnItem(text)

    #expect(built.callouts.count == 1)
    let callout = try #require(built.callouts.first)
    #expect(callout.kind == .warning)
    #expect(callout.title == Triage.ruleTitle(rule.reason))
  }

  /// The rule's own callout, which names the failed jobs, becomes the body of its one callout.
  @Test(arguments: asks)
  func theRunsCalloutCarriesTheRulesOwnCallouts(_ text: String) throws {
    let rule = try depotRule()
    try #require(!rule.callouts.isEmpty)

    let body = try #require(try depotTurnItem(text).callouts.first).body

    for own in rule.callouts { #expect(body.contains(own.body), "\(body)") }
  }

  @Test func aYesNoOfferGivesYesAndNoThenTheRulesButton() throws {
    let rule = try depotRule()

    let built = try depotTurnItem(try replyFixture("rule-hides-question"))

    #expect(built.options == [yes, no] + appendedByRule(rule.options))
  }

  /// Decision 5 of the Stage 2 plan: Yes and No stay unrecommended, and the rule's button is never the main one.
  @Test func noButtonIsTheMainOneBesideAYesNoOffer() throws {
    let built = try depotTurnItem(yesNoOffer)

    #expect(built.options.filter(\.recommended).isEmpty)
    #expect(built.primary == nil)
  }

  /// Only an offer that a yes or no answers gets Yes and No. A question, even one that reads as yes or no, gets none.
  @Test(arguments: [proseQuestion, choiceOffer, nextStep, yesNoLikeQuestion])
  func aNonYesNoAskGivesOnlyTheRulesButtonUnrecommended(_ text: String) throws {
    let rule = try depotRule()

    let built = try depotTurnItem(text)

    #expect(built.options == appendedByRule(rule.options))
  }

  /// The plan's goal: a rule beside the reply adds its button, never the main one, even when it is the only button.
  @Test(arguments: [proseQuestion, choiceOffer, nextStep, yesNoLikeQuestion])
  func aLoneRuleButtonBesideAnAskIsNotTheMainOption(_ text: String) throws {
    try #require(try depotRule().options.count == 1)

    #expect(try depotTurnItem(text).primary == nil)
  }

  @Test func theModelsSummaryGivesTheItemBesideTheRun() throws {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion), triageEvent(1, options: [postgres]),
      try prEvent(2, depotPR()),
    ])
    let rule = try depotRule()

    let built = try #require(item(f, now: 10))

    #expect(built.source == .summary)
    #expect(built.title == "Pick a database")
    #expect(built.options.map(\.label) == ["Postgres"] + rule.options.map(\.label))
    #expect(built.options.last?.recommended == false)
  }

  /// A wait's outcome is a rule that leads the state, and the turn still gives the item.
  @Test func aWaitOutcomeBesideAQuestionGivesTheTurnsItem() throws {
    let text = try replyFixture("rule-hides-question")
    var f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(2, 1, text)])
    f.waitOutcome = "CI passed on #4"
    let v = Attention.evaluate(session(), f, now: 1000)
    try #require(v.source == .rule, "\(v.state): \(v.reason)")

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(fromTurn(built))
    #expect(built.callouts.map(\.title) == [Triage.ruleTitle(v.reason)])
  }
}

// MARK: Where the rule's item stays

@Suite struct TriageReplyRuleGuards {
  @Test(arguments: [asksNothing, "Pushed."])
  func aReplyThatAsksNothingLeavesTheRuleItemsCalloutsAndOptions(_ text: String) throws {
    let (built, v) = try depotItem(text)

    try #require(built.source == .rule)
    #expect(built.callouts == v.callouts)
    #expect(built.options == v.options)
  }

  @Test(arguments: ["", "   ", "\n\n \n"])
  func anEmptyReplyLeavesTheRuleItemAsItIs(_ text: String) throws {
    let (built, v) = try depotItem(text)

    try #require(built.source == .rule)
    #expect(built.callouts == v.callouts)
    #expect(built.options == v.options)
    #expect(built.summary == Triage.ruleItem(v).summary)
  }

  /// A prompt starts a turn, so the reply's ask is no longer open.
  @Test func whileATurnRunsTheItemStaysTheRules() throws {
    let text = try replyFixture("rule-hides-question")
    var f = try depotFacts(text)
    let v = try depotRule()
    f.apply(event("UserPromptSubmit", 3, ["prompt": "watch CI"]))
    try #require(f.turnRunning)
    try #require(f.lastReply == text, "the prompt kept the reply that asks")

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(built.source == .rule)
    #expect(!hasAnswers(built))
    #expect(built.options == v.options)
  }

  /// The session never answered the prompt, so the ask of its last reply is open again. A usage limit changes nothing
  /// while another rule gives the verdict.
  @Test(arguments: [
    event("StopFailure", 4, ["error": "rate_limit"]), event("idle", 4), event("exited", 4), event("stopped", 4),
  ])
  func aTurnThatEndsWithoutAStopLeavesTheAskOpen(_ end: Event) throws {
    var f = try depotFacts(yesNoOffer)
    f.apply(event("UserPromptSubmit", 3, ["prompt": "Yes"]))
    f.apply(end)
    try #require(!f.turnRunning)

    let built = try #require(Triage.item(f, try depotRule(), kind: .work))

    #expect(fromTurn(built))
    #expect(hasAnswers(built))
  }

  /// The user must fix what stopped claude before any answer reaches it.
  @Test(
    arguments: ["Yes", "<task-notification>the job ended</task-notification>"],
    [
      [event("StopFailure", 4, ["error": "rate_limit"])],
      [event("StopFailure", 4, ["error": "authentication_failed"])],
      [event("exited", 4), event("resumed", 5), event("trust_closed", 6)],
    ])
  func whatStoppedThePromptKeepsItsItem(_ prompt: String, _ end: [Event]) throws {
    var f = try depotFacts(yesNoOffer)
    for e in [event("UserPromptSubmit", 3, ["prompt": .string(prompt)])] + end { f.apply(e) }
    let v = Attention.evaluate(session(), f, now: 10)

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(built.source == .rule)
    #expect(built.title == Triage.ruleItem(v).title)
    #expect(!hasAnswers(built))
  }

  @Test func aStopAfterThePromptGivesTheNewReplysItem() throws {
    var f = try depotFacts(asksNothing)
    let v = try depotRule()
    f.apply(event("UserPromptSubmit", 3, ["prompt": "go on"]))
    f.apply(event("Stop", 4, ["last_assistant_message": .string(yesNoOffer)]))

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(fromTurn(built))
  }

  @Test func anImportedReplysAskGivesTheTurnsItem() throws {
    var f = try depotFacts(asksNothing)
    let v = try depotRule()
    f.apply(event("UserPromptSubmit", 3, ["prompt": "go on"]))
    f.apply(event("idle", 4))
    f.apply(event("imported", 5, ["lastReply": .string(yesNoOffer), "hasReplies": .bool(true)]))
    try #require(!f.turnRunning)

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(fromTurn(built))
  }

  /// A Stop that sbd never saw leaves the transcript's reply for `reconciled` to recover.
  @Test func aReconciledReplysAskGivesTheTurnsItem() throws {
    var f = try depotFacts(asksNothing)
    let v = try depotRule()
    f.apply(event("UserPromptSubmit", 3, ["prompt": "go on"]))
    f.apply(event("idle", 4))
    f.apply(event("reconciled", 5, ["lastReply": .string(yesNoOffer)]))
    try #require(!f.turnRunning)

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(fromTurn(built))
  }

  @Test func aReconciledCopyOfTheReplyLeavesItsAskOpen() throws {
    var f = try depotFacts(yesNoOffer)
    f.apply(event("UserPromptSubmit", 3, ["prompt": "Yes"]))
    f.apply(event("reconciled", 4, ["lastReply": .string(yesNoOffer)]))
    f.apply(event("idle", 5))
    try #require(!f.turnRunning)

    let built = try #require(Triage.item(f, try depotRule(), kind: .work))

    #expect(fromTurn(built))
    #expect(hasAnswers(built))
  }

  @Test func aCardKeepsItsItem() throws {
    var f = try depotFacts(try replyFixture("rule-hides-question"))
    let v = try depotRule()
    f.cards = facts(permissionTurn()).cards
    try #require(!f.cards.isEmpty)
    try #require(!f.turnRunning)

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(built.source == .card)
    #expect(built.options.map(\.label) == ["Allow", "Deny"])
  }

  @Test func aSessionCardKeepsItsItem() throws {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), try summaryEvent(2, 1, sessionCard),
      stop(3, 2, try replyFixture("rule-hides-question")), try prEvent(4, depotPR()),
    ])

    let built = try #require(Triage.item(f, Attention.evaluate(session(), f, now: 10), kind: .work))

    #expect(built.source == .session)
    #expect(!hasAnswers(built))
  }

  @Test func theOperatorsReportItemKeepsItsItem() throws {
    let f = opRouted(
      operatorSession(),
      facts([
        opPrompt(1, "hello"), stop(2, 2, try replyFixture("rule-hides-question")),
        opReport(3, "Should I pause the rollout?"),
      ]))
    let v = opVerdict(operatorSession(), f)

    let built = try #require(Triage.item(f, v, kind: .operator))

    #expect(built.source == .report)
    #expect(built.options.map(\.action) == [.reply])
  }

  /// An overdue wait that sbd could not route gives the operator a held item, which the reply's ask does not replace.
  @Test func theOperatorsHeldWaitItemKeepsItsItem() throws {
    let s = operatorSession(waits: [overdueWait])
    let f = opRouted(s, facts([opPrompt(1, "hello"), stop(2, 2, try replyFixture("rule-hides-question"))]))
    let v = opVerdict(s, f)
    try #require(v.fromOperator, "\(v.state) \(v.reason)")

    let built = try #require(Triage.item(f, v, kind: .operator))

    #expect(built.source == .report)
    #expect(built.options.isEmpty)
  }

  /// A failed removal's item offers Retry and Keep, so the reply's ask does not replace it.
  @Test func aFailedRemovalKeepsTheRuleItem() throws {
    var s = session()
    var removal = Removal(requested: 0, notBefore: 0, worktree: true, branch: true, remoteBranch: false, resolve: [])
    removal.state = .failed
    removal.error = "git worktree remove failed"
    s.removal = removal
    let f = try depotFacts(try replyFixture("rule-hides-question"))
    let v = Attention.evaluate(s, f, now: 10)
    try #require(v.reason.hasPrefix("Delete failed"), "\(v.state) \(v.reason)")

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(built.source == .rule)
    #expect(!hasAnswers(built))
    #expect(built.options == v.options)
  }

  /// A due pause's item is about the pause, so claude's last reply before the pause does not replace it.
  @Test func aDuePauseKeepsItsItem() throws {
    let s = pausedSession(pauseOf(reason: "waiting on the deploy", remindAt: 5, remindAfter: 5 * Attention.dayMs))
    let f = try depotFacts(try replyFixture("rule-hides-question"))
    let v = Attention.evaluate(s, f, now: 10)
    try #require(v.pauseDue == .reminder, "\(v.state) \(v.reason)")

    let built = try #require(Triage.item(f, v, kind: .work))

    #expect(!fromTurn(built))
    #expect(!hasAnswers(built))
  }

  /// Risk 4 of the plan: a due pause must not start a triage summary, which would call a model.
  @Test func aDuePauseNeedsNoSummary() throws {
    let s = pausedSession(pauseOf(reason: "waiting on the deploy", remindAt: 5, remindAfter: 5 * Attention.dayMs))
    let f = try depotFacts(try replyFixture("rule-hides-question"))
    let v = Attention.evaluate(s, f, now: 10)
    try #require(v.pauseDue == .reminder, "\(v.state) \(v.reason)")

    #expect(!Triage.needsSummary(f, v))
  }
}

// MARK: The item's source and the app's reply display agree

@Suite struct TriageReplyParity {
  static let replies = [
    proseQuestion, yesNoOffer, choiceOffer, nextStep, yesNoLikeQuestion, asksNothing, "Pushed.", "", "   ",
    "  \n\t\n ",
  ]

  /// Replies past the character or line limit, one that asks and one that asks nothing of each.
  static let longReplies = [
    sizedReply(characters: 1_201, ending: "Want me to push?"), sizedReply(lines: 21, ending: "Want me to push?"),
    sizedReply(characters: 1_201, ending: "Done."), sizedReply(lines: 21, ending: "Done."),
  ]

  @Test(arguments: replies + longReplies)
  func theItemComesFromTheTurnExactlyWhenReplyAskFindsAnAsk(_ text: String) throws {
    let (built, _) = try depotItem(text)

    #expect(fromTurn(built) == (Triage.replyAsk(text) != nil), "\(built.source)")
  }

  @Test(arguments: replies + longReplies)
  func theRulesItemShowsNoReply(_ text: String) throws {
    let f = try depotFacts(text)
    let built = try #require(Triage.item(f, try depotRule(), kind: .work))
    try #require(built.source == .rule || fromTurn(built))

    let p = Triage.replyPresentation(item: built, reply: f.lastReply ?? "", listOpen: false)

    if built.source == .rule { #expect(p == .none, "\(p)") }
  }

  /// A rule item built while a turn runs, such as an open prompt's, keeps the earlier turn's reply in `lastReply`.
  @Test func aRuleItemBuiltWhileATurnRunsShowsNoEarlierQuestion() throws {
    let text = try replyFixture("rule-hides-question")
    var f = try depotFacts(text)
    let v = try depotRule()
    f.apply(event("UserPromptSubmit", 3, ["prompt": "watch CI"]))
    try #require(f.turnRunning)
    try #require(Triage.replyAsk(f.lastReply ?? "") != nil, "the earlier reply still asks")

    let built = try #require(Triage.item(f, v, kind: .work))
    let p = Triage.replyPresentation(item: built, reply: f.lastReply ?? "", listOpen: false)

    #expect(built.source == .rule)
    #expect(p == .none)
  }

  @Test(arguments: replies + longReplies)
  func yesAndNoAppearExactlyForAYesNoOffer(_ text: String) throws {
    let (built, _) = try depotItem(text)
    let isYesNoOffer: Bool
    if case .offer(let o) = Attention.classify(text) {
      isYesNoOffer = OfferText.isYesNo(o)
    } else {
      isYesNoOffer = false
    }

    #expect(built.options.contains(yes) == isYesNoOffer)
    #expect(built.options.contains(no) == isYesNoOffer)
  }
}

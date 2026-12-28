import Foundation
import Testing

@testable import SwitchboardCore

/// A reply that asks for a decision without a question mark, so only the model's summary says that it asks.
private let quietAsk = "Both caches pass the tests.\n\nTell me which cache to keep."
private let offerAsk = "I wrote the cache.\n\nWant me to run the tests?"
private let cacheOptions = [
  TriageOption(label: "Keep the disk cache", message: "Keep the disk cache.", recommended: true),
  TriageOption(label: "Keep the memory cache", message: "Keep the memory cache."),
]
private let askingKinds: [TriageKind] = [.decision, .question, .approval]
private let hourMs: Int64 = 3_600_000

private func pendingDecisions() throws -> [PendingDecision] {
  try JSONCoding.convert(threeDecisions, to: [PendingDecision].self)
}

/// The `triage` event with the model's summary of the turn that ended at Stop `stop`.
private func modelSummary(
  forStop stop: Int64 = 1, at t: Int64, title: String = "Pick a cache", kind: TriageKind = .decision,
  options: [TriageOption] = cacheOptions, decisions: [PendingDecision] = []
) throws -> Event {
  let encoded = try options.map { try JSON(encoding: $0) }
  var out = triageEvent(stop, title: title, summary: "Both caches pass.", options: encoded, kind: kind)
  out.t = t
  if !decisions.isEmpty {
    var data = try #require(out.data.object)
    data["decisions"] = try JSON(encoding: decisions)
    out.data = .object(data)
  }
  return out
}

/// Applies the `ack` event that `Service.acknowledge` records at `t`. sbd refuses the `ack` of a session that shows
/// no Inbox item, so this then records nothing.
private func acknowledge(_ f: inout SessionFacts, _ s: Session = session(), at t: Int64) throws {
  let shown = shownVerdict(f, s, at: t)
  guard AttentionState.inbox.contains(shown.state) else { return }
  let ack = Acknowledgment(Attention.evaluate(s, f, now: t), f, item: Triage.item(f, shown, kind: s.kind))
  f.apply(event("ack", t, try #require(try JSON(encoding: ack).object)))
}

private func shownVerdict(_ f: SessionFacts, _ s: Session = session(), at t: Int64) -> Verdict {
  Attention.shown(
    Attention.evaluate(s, f, now: t), f, now: t, acknowledgedMs: RecheckSettings().acknowledgedMs, kind: s.kind)
}

/// The suites nest under one name, so `--filter OpenAskTests` runs them all.
@Suite struct OpenAskTests {}

// MARK: Acknowledging a rule beside an ask

/// A rule whose item leads the item of a reply that ends without a question mark.
enum LeadingRule: String, CaseIterable, Sendable {
  case conflict, readyToMerge, overdueWait, uncommittedChanges

  var state: AttentionState { self == .readyToMerge ? .readyToMerge : .needsYou }

  func session() -> Session {
    guard self == .overdueWait else { return withWaits(nil) }
    return withWaits([Wait(id: "w1", kind: .ci, pr: Wait.PullRequest(number: 1), created: 0, recheck: 5)])
  }

  /// The facts of a turn that ended with `reply` at Stop 1, and then what the rule reads.
  func endedTurn(_ reply: String) throws -> SessionFacts {
    var events = [event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, reply)]
    switch self {
    case .conflict: events.append(try prEvent(2, samplePR(mergeable: .conflicting)))
    case .readyToMerge: events.append(try prEvent(2, readyPR()))
    case .overdueWait: break
    case .uncommittedChanges:
      events += [try prEvent(2, samplePR(state: .merged)), event("worktree", 3, ["dirty": 2])]
    }
    return facts(events)
  }
}

extension OpenAskTests {
  @Suite struct AcknowledgedRule {
    /// The facts of a session whose rule leads the model's decision, which it checks.
    private func decisionBehind(_ rule: LeadingRule) throws -> SessionFacts {
      try #require(Attention.classify(quietAsk) == .other)
      var f = try rule.endedTurn(quietAsk)
      f.apply(try modelSummary(at: 6))
      let v = Attention.evaluate(rule.session(), f, now: 10)
      try #require(v.source == .rule && v.state == rule.state, "\(v.state): \(v.reason)")
      return f
    }

    private func expectTheDecision(
      _ f: SessionFacts, _ s: Session, at t: Int64, title: String = "Pick a cache",
      sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
      let v = shownVerdict(f, s, at: t)
      #expect(v.state == .needsYou, "\(v.reason)", sourceLocation: sourceLocation)
      #expect(!v.acknowledged, sourceLocation: sourceLocation)
      let item = try #require(Triage.item(f, v, kind: s.kind), sourceLocation: sourceLocation)
      #expect(item.source == .summary, sourceLocation: sourceLocation)
      #expect(item.title == title, sourceLocation: sourceLocation)
      #expect(
        Array(item.options.map(\.label).prefix(2)) == cacheOptions.map(\.label), sourceLocation: sourceLocation)
    }

    @Test(arguments: LeadingRule.allCases)
    func theFirstAckShowsTheDecision(_ rule: LeadingRule) throws {
      var f = try decisionBehind(rule)

      try acknowledge(&f, rule.session(), at: 10)

      try expectTheDecision(f, rule.session(), at: 11)
    }

    @Test(arguments: LeadingRule.allCases)
    func theSecondAckMovesTheSessionToWaiting(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try decisionBehind(rule)
      try acknowledge(&f, s, at: 10)
      try #require(shownVerdict(f, s, at: 11).state == .needsYou)

      try acknowledge(&f, s, at: 20)

      let v = shownVerdict(f, s, at: 21)
      #expect(v.state == .waiting)
      #expect(v.acknowledged)
      #expect(Triage.item(f, v, kind: s.kind) == nil)
    }

    @Test(arguments: LeadingRule.allCases)
    func unackAfterBothAcksBringsAnItemBack(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try decisionBehind(rule)
      try acknowledge(&f, s, at: 10)
      try acknowledge(&f, s, at: 20)
      try #require(shownVerdict(f, s, at: 21).acknowledged)

      f.apply(event("unack", 30))

      let v = shownVerdict(f, s, at: 31)
      #expect(AttentionState.inbox.contains(v.state))
      #expect(!v.acknowledged)
      #expect(Triage.item(f, v, kind: s.kind) != nil)
    }

    /// A Stop that no prompt precedes leaves the acknowledgment in the facts.
    @Test(arguments: LeadingRule.allCases)
    func theDecisionOfALaterStopIsNotAcknowledged(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try decisionBehind(rule)
      try acknowledge(&f, s, at: 10)
      try acknowledge(&f, s, at: 20)

      f.apply(stop(30, 30, quietAsk))
      f.apply(try modelSummary(forStop: 30, at: 31, title: "Pick a cache size"))

      try #require(f.acknowledgment != nil)
      try expectTheDecision(f, s, at: 40, title: "Pick a cache size")
    }

    /// sbd missed the turn's hooks and read its reply from the transcript, so no Stop recorded the reply.
    @Test(arguments: LeadingRule.allCases)
    func theDecisionOfAReplyReadFromTheTranscriptTakesItsOwnAck(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try rule.endedTurn("Pushed.")
      f.apply(event("reconciled", 20, ["lastReply": .string(quietAsk), "lastActivity": 20], id: 20))
      f.apply(try modelSummary(forStop: 20, at: 21))
      try acknowledge(&f, s, at: 30)
      try expectTheDecision(f, s, at: 31)

      try acknowledge(&f, s, at: 40)

      #expect(shownVerdict(f, s, at: 41).acknowledged)
    }

    @Test func theDecisionOfANewTurnNeedsItsOwnAck() throws {
      let s = LeadingRule.conflict.session()
      var f = try decisionBehind(.conflict)
      try acknowledge(&f, s, at: 10)
      try acknowledge(&f, s, at: 20)
      f.apply(event("UserPromptSubmit", 30, ["prompt": "Compare the sizes."]))
      f.apply(stop(31, 31, quietAsk))
      f.apply(try modelSummary(forStop: 31, at: 32, title: "Pick a cache size"))

      try acknowledge(&f, s, at: 40)

      try expectTheDecision(f, s, at: 41, title: "Pick a cache size")
    }

    @Test(arguments: LeadingRule.allCases)
    func anAckBeforeTheSummaryDoesNotHideTheDecision(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try rule.endedTurn(quietAsk)
      try acknowledge(&f, s, at: 10)
      try #require(shownVerdict(f, s, at: 11).acknowledged)

      f.apply(try modelSummary(at: 12))

      try expectTheDecision(f, s, at: 13)
    }

    @Test func anAckOfAReplyBeforeItsSummaryDoesNotHideTheDecision() throws {
      var f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, quietAsk)])
      try acknowledge(&f, at: 10)
      try #require(shownVerdict(f, at: 11).acknowledged)

      f.apply(try modelSummary(at: 12))

      try expectTheDecision(f, session(), at: 13)
    }

    /// Without the decision, the acknowledged session would be Done.
    @Test func aDecisionThatArrivesAfterTheAckKeepsASessionWithoutAPRInTheInbox() throws {
      let folder = event("worktree", 11, ["dirty": 0, "gone": false, "onDefault": true])
      var f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, quietAsk)])
      try acknowledge(&f, at: 10)
      f.apply(folder)
      try #require(shownVerdict(f, at: 12).state == .done)

      f.apply(try modelSummary(at: 12))

      try expectTheDecision(f, session(), at: 13)
    }

    @Test(arguments: LeadingRule.allCases)
    func theRulesItemSaysThatTheDecisionComesNext(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try decisionBehind(rule)

      let item = try #require(Triage.item(f, shownVerdict(f, s, at: 10), kind: s.kind))

      #expect(item.askBehind)
      #expect(try JSONCoding.convert(try JSON(encoding: item), to: TriageItem.self).askBehind)
      for option in item.options where option.action == .dismiss {
        #expect(option.detail?.contains("question takes the item's place") == true)
      }
      #expect(item.options.contains { $0.action == .dismiss } == (rule == .readyToMerge))

      try acknowledge(&f, s, at: 10)
      let decision = try #require(Triage.item(f, shownVerdict(f, s, at: 11), kind: s.kind))
      #expect(!decision.askBehind)
    }

    @Test(arguments: LeadingRule.allCases)
    func onlyTheFirstAckLeavesTheDecisionInPlaceOfTheRule(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try decisionBehind(rule)
      func replaces(at t: Int64) -> Bool {
        shownVerdict(f, s, at: t).replacesAcknowledged
      }
      #expect(!replaces(at: 10))

      try acknowledge(&f, s, at: 10)
      #expect(replaces(at: 11))

      try acknowledge(&f, s, at: 20)
      #expect(!replaces(at: 21))
    }

    @Test func aFailedRemovalDoesNotGiveWayToTheDecision() throws {
      var s = session()
      var removal = Removal(requested: 0, notBefore: 0, worktree: true, branch: true, remoteBranch: false, resolve: [])
      removal.state = .failed
      removal.error = "the folder is busy"
      s.removal = removal
      var f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, quietAsk)])
      f.apply(try modelSummary(at: 6))

      try acknowledge(&f, s, at: 10)

      #expect(shownVerdict(f, s, at: 11).acknowledged)
    }

    @Test func theRuleComesBackBesideTheDecisionAfterTheRecheckTime() throws {
      let s = LeadingRule.conflict.session()
      var f = try LeadingRule.conflict.endedTurn(quietAsk)
      f.apply(try modelSummary(at: 6))
      try acknowledge(&f, s, at: 10)

      let v = shownVerdict(f, s, at: 10 + RecheckSettings().acknowledgedMs)

      #expect(v.source == .reply)
      #expect(v.also.first?.reason.contains("time to recheck") == true)
      #expect(!v.replacesAcknowledged)
    }

    @Test func anAckAfterTheRecheckTimeStillCoversTheDecision() throws {
      let s = LeadingRule.conflict.session()
      var f = try LeadingRule.conflict.endedTurn(quietAsk)
      f.apply(try modelSummary(at: 6))
      try acknowledge(&f, s, at: 10)
      try acknowledge(&f, s, at: 20)
      let expired = 20 + RecheckSettings().acknowledgedMs
      try #require(shownVerdict(f, s, at: expired).state == .needsYou)

      try acknowledge(&f, s, at: expired)

      #expect(shownVerdict(f, s, at: expired + 1).acknowledged)
    }

    /// The session and the event once `rule` no longer applies, with no new turn.
    private func ended(_ rule: LeadingRule, at t: Int64, head: String = samplePRHead) throws -> (Session, Event) {
      switch rule {
      case .overdueWait: (session(), event("wait-cleared", t))
      case .conflict: (session(), try prEvent(t, samplePR(headSha: head)))
      case .readyToMerge, .uncommittedChanges: throw RuleStays()
      }
    }

    private struct RuleStays: Error {}

    @Test(arguments: [LeadingRule.overdueWait, .conflict])
    func anAcknowledgedDecisionStaysAcknowledgedWhenItsRuleEnds(_ rule: LeadingRule) throws {
      var f = try decisionBehind(rule)
      try acknowledge(&f, rule.session(), at: 10)
      try acknowledge(&f, rule.session(), at: 20)
      let (s, end) = try ended(rule, at: 30)

      f.apply(end)

      try #require(Attention.evaluate(s, f, now: 31).source == .reply)
      let v = shownVerdict(f, s, at: 31)
      #expect(v.state == .waiting, "\(v.reason)")
      #expect(v.acknowledged)
      #expect(Triage.item(f, v, kind: s.kind) == nil)
    }

    @Test(arguments: [LeadingRule.overdueWait, .conflict])
    func aDecisionBehindARuleThatEndsNeedsItsOwnAck(_ rule: LeadingRule) throws {
      var f = try decisionBehind(rule)
      try acknowledge(&f, rule.session(), at: 10)
      let (s, end) = try ended(rule, at: 30)

      f.apply(end)

      try expectTheDecision(f, s, at: 31)
    }

    @Test func anAcknowledgedDecisionComesBackAtANewHeadCommit() throws {
      var f = try decisionBehind(.conflict)
      try acknowledge(&f, at: 10)
      try acknowledge(&f, at: 20)
      let (s, end) = try ended(.conflict, at: 30, head: "head2")

      f.apply(end)

      try expectTheDecision(f, s, at: 31)
    }

    /// The second acknowledgment of the rule covers the new head commit, where the user hasn't seen the decision.
    @Test func anAckOfTheRuleAtANewHeadCommitLeavesTheDecision() throws {
      var f = try decisionBehind(.conflict)
      try acknowledge(&f, at: 10)
      try acknowledge(&f, at: 20)
      f.apply(try prEvent(30, samplePR(headSha: "head2", mergeable: .conflicting)))
      let item = try #require(Triage.item(f, shownVerdict(f, at: 31), kind: .work))
      #expect(item.askBehind)

      try acknowledge(&f, at: 40)

      try expectTheDecision(f, session(), at: 41)
    }

    @Test(arguments: [LeadingRule.overdueWait, .conflict])
    func anAcknowledgedDecisionWhoseRuleEndedComesBackAfterTheRecheckTime(_ rule: LeadingRule) throws {
      var f = try decisionBehind(rule)
      try acknowledge(&f, rule.session(), at: 10)
      try acknowledge(&f, rule.session(), at: 20)
      let (s, end) = try ended(rule, at: 30)
      f.apply(end)

      let v = shownVerdict(f, s, at: 20 + RecheckSettings().acknowledgedMs)

      #expect(v.state == .needsYou)
      #expect(v.reason.contains("time to recheck"), "\(v.reason)")
    }

    @Test(arguments: [LeadingRule.overdueWait, .conflict])
    func theDecisionOfALaterStopIsNotAcknowledgedOnceTheRuleEnds(_ rule: LeadingRule) throws {
      var f = try decisionBehind(rule)
      try acknowledge(&f, rule.session(), at: 10)
      try acknowledge(&f, rule.session(), at: 20)
      let (s, end) = try ended(rule, at: 30)
      f.apply(end)

      f.apply(stop(40, 40, quietAsk))
      f.apply(try modelSummary(forStop: 40, at: 41, title: "Pick a cache size"))

      try expectTheDecision(f, s, at: 50, title: "Pick a cache size")
    }

    /// The acknowledgment of a reply covers no rule that leads it later.
    @Test func anOverdueWaitLeadsAfterTheAckOfADecisionThatNoRuleLed() throws {
      let s = LeadingRule.overdueWait.session()
      var f = try LeadingRule.overdueWait.endedTurn(quietAsk)
      f.apply(try modelSummary(at: 2))
      try acknowledge(&f, at: 3)
      try #require(shownVerdict(f, at: 4).acknowledged)

      let v = shownVerdict(f, s, at: 10)

      #expect(v.state == .needsYou)
      #expect(v.source == .rule)
      #expect(Triage.item(f, v, kind: s.kind)?.askBehind == false)
    }

    @Test func oneAckCoversADecisionThatNoRuleLeads() throws {
      var f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, quietAsk)])
      f.apply(try modelSummary(at: 6))
      try expectTheDecision(f, session(), at: 9)

      try acknowledge(&f, at: 10)

      #expect(shownVerdict(f, at: 11).acknowledged)
    }

    @Test(arguments: askingKinds, [true, false])
    func eachAskingKindWithOptionsOrDecisionsStaysInTheInbox(_ kind: TriageKind, _ withOptions: Bool) throws {
      var f = try LeadingRule.conflict.endedTurn(quietAsk)
      f.apply(
        try modelSummary(
          at: 6, kind: kind, options: withOptions ? cacheOptions : [],
          decisions: withOptions ? [] : pendingDecisions()))

      try acknowledge(&f, at: 10)

      let v = shownVerdict(f, at: 11)
      #expect(v.state == .needsYou)
      #expect(Triage.item(f, v, kind: .work)?.kind == kind)
    }

    @Test(arguments: [TriageKind.review, .action, .info])
    func oneAckIsEnoughForASummaryOfAnotherKind(_ kind: TriageKind) throws {
      var f = try LeadingRule.conflict.endedTurn(quietAsk)
      f.apply(try modelSummary(at: 6, kind: kind))

      try acknowledge(&f, at: 10)

      #expect(shownVerdict(f, at: 11).acknowledged)
    }

    @Test(arguments: askingKinds)
    func oneAckIsEnoughForASummaryWithoutChoices(_ kind: TriageKind) throws {
      var f = try LeadingRule.conflict.endedTurn(quietAsk)
      f.apply(try modelSummary(at: 6, kind: kind, options: []))

      try acknowledge(&f, at: 10)

      #expect(shownVerdict(f, at: 11).acknowledged)
    }

    /// The item of such a reply shows the ask and the rule together.
    @Test(arguments: LeadingRule.allCases, [proseQuestion, offerAsk])
    func oneAckCoversAReplyThatEndsInAQuestionAndItsRule(_ rule: LeadingRule, _ reply: String) throws {
      let s = rule.session()
      var f = try rule.endedTurn(reply)
      f.apply(try modelSummary(at: 6))

      try acknowledge(&f, s, at: 10)

      let v = shownVerdict(f, s, at: 11)
      #expect(v.state == .waiting)
      #expect(v.acknowledged)
    }

    @Test(arguments: LeadingRule.allCases)
    func aSummaryThatArrivesAfterTheAckOfAQuestionLeavesItAcknowledged(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try rule.endedTurn(proseQuestion)
      try acknowledge(&f, s, at: 10)

      f.apply(try modelSummary(at: 12))

      #expect(shownVerdict(f, s, at: 13).acknowledged)
    }

    @Test(arguments: LeadingRule.allCases)
    func oneAckCoversTheSessionsOwnCardAndItsRule(_ rule: LeadingRule) throws {
      let s = rule.session()
      var f = try rule.endedTurn(quietAsk)
      f.apply(try summaryEvent(9, 4, sessionCard))
      f.apply(try modelSummary(at: 6))
      try #require(Triage.item(f, shownVerdict(f, s, at: 9), kind: s.kind)?.source == .session)

      try acknowledge(&f, s, at: 10)

      #expect(shownVerdict(f, s, at: 11).acknowledged)
    }

    /// sbd's own rules read `evaluate`, and the summary arrives after the turn.
    @Test(arguments: LeadingRule.allCases)
    func theSummaryDoesNotChangeTheEvaluatedVerdict(_ rule: LeadingRule) throws {
      let before = Attention.evaluate(rule.session(), try rule.endedTurn(quietAsk), now: 10)

      let after = Attention.evaluate(rule.session(), try decisionBehind(rule), now: 10)

      #expect(after == before)
      #expect(after.source == before.source)
      #expect(after.holdKinds == before.holdKinds)
    }
  }
}

// MARK: Stale

/// An ask that waits on the user, in each form that a session can make one.
enum OpenAskShape: String, CaseIterable, Sendable {
  case question, offer, card, cardWithDecisions, summary, summaryWithDecisions

  var state: AttentionState { self == .offer ? .canContinue : .needsYou }

  func events() throws -> [Event] {
    let reply =
      switch self {
      case .question: proseQuestion
      case .offer: offerAsk
      case .card, .cardWithDecisions, .summary, .summaryWithDecisions: quietAsk
      }
    var events = launched + [event("UserPromptSubmit", 1, ["prompt": "go"])]
    switch self {
    case .card: events.append(try summaryEvent(9, 2, sessionCard))
    case .cardWithDecisions:
      events.append(
        try summaryEvent(
          9, 2,
          TriageSummary(
            title: "Answer three questions", kind: .decision, summary: "It needs three calls.",
            decisions: try pendingDecisions())))
    case .question, .offer, .summary, .summaryWithDecisions: break
    }
    events.append(stop(1, 3, reply))
    switch self {
    case .summary: events.append(try modelSummary(at: 4))
    case .summaryWithDecisions:
      events.append(try modelSummary(at: 4, options: [], decisions: try pendingDecisions()))
    case .question, .offer, .card, .cardWithDecisions: break
    }
    return events
  }
}

/// sbd started the session, so no rule for an import applies to it.
private let launched = [event("started", 0), event("SessionStart", 0)]

private let idleStop = [event("stopped", 900_000), event("SessionEnd", 900_001, ["reason": "other"])]

/// More than `staleAfterMs` after every event that `OpenAskShape` and `idleStop` give.
private let afterStale = Attention.staleAfterMs + hourMs

extension OpenAskTests {
  @Suite struct StaleAsk {
    @Test(arguments: OpenAskShape.allCases, [false, true])
    func anUnansweredAskKeepsItsVerdict(_ shape: OpenAskShape, _ stopped: Bool) throws {
      let f = facts(try shape.events() + (stopped ? idleStop : []))
      let early = Attention.evaluate(session(), f, now: hourMs)
      try #require(early.state == shape.state, "\(early.state): \(early.reason)")

      let late = Attention.evaluate(session(), f, now: afterStale)

      #expect(late == early)
      #expect(Triage.item(f, late, kind: .work) == Triage.item(f, early, kind: .work))
    }

    /// A job's report started the last turn, whose reply asks nothing.
    @Test func aQuestionThatAJobReportLeftOpenStaysInTheInbox() throws {
      let report = Event(
        id: 5, session: "s1", t: 5, kind: "UserPromptSubmit",
        data: ["prompt": "<task-notification>\n<status>completed</status>\n</task-notification>"])
      let f = facts(try OpenAskShape.question.events() + [report, stop(6, 6, "The job finished.")])
      try #require(f.askReply == proseQuestion)

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .needsYou)
    }

    @Test func aSummaryThatAsksNothingGoesStale() throws {
      let f = facts(
        launched + [
          event("UserPromptSubmit", 1, ["prompt": "go"]), stop(1, 3, quietAsk), try modelSummary(at: 4, kind: .info),
        ])

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .stale)
    }

    @Test func aCardWithoutChoicesGoesStale() throws {
      let card = TriageSummary(title: "Read the result", kind: .info, summary: "The cache works.")
      let f = facts(
        launched + [
          event("UserPromptSubmit", 1, ["prompt": "go"]), try summaryEvent(9, 2, card), stop(1, 3, "The cache works."),
        ])

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .stale)
    }

    /// The turn that the answer started ended without a Stop, so the last reply is still the ask.
    @Test(arguments: OpenAskShape.allCases)
    func anAskThatAPromptAnsweredGoesStale(_ shape: OpenAskShape) throws {
      let f = facts(
        try shape.events() + [event("UserPromptSubmit", 10, ["prompt": "Keep the disk cache."]), event("idle", 11)])
      try #require(!f.turnRunning)

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .stale)
    }

    @Test(arguments: OpenAskShape.allCases)
    func anAcknowledgedAskGoesStaleTwoDaysAfterTheAcknowledgment(_ shape: OpenAskShape) throws {
      let acked = Attention.dayMs
      var f = facts(try shape.events())
      try acknowledge(&f, at: acked)

      #expect(Attention.evaluate(session(), f, now: acked + Attention.staleAfterMs).state == shape.state)
      #expect(Attention.evaluate(session(), f, now: acked + Attention.staleAfterMs + 1).state == .stale)
    }

    @Test(arguments: OpenAskShape.allCases)
    func anAskWhoseAcknowledgmentWasUndoneStaysInTheInbox(_ shape: OpenAskShape) throws {
      var f = facts(try shape.events())
      try acknowledge(&f, at: 10)
      f.apply(event("unack", 20))

      #expect(Attention.evaluate(session(), f, now: afterStale).state == shape.state)
    }

    /// The turn's permission prompt, which the user acknowledged and then answered, before the turn's reply.
    private func turnWithAnAcknowledgedPrompt(then rest: [Event]) throws -> SessionFacts {
      var f = facts(launched + permissionTurn())
      try acknowledge(&f, at: 4)
      f.apply(event("PostToolUse", 5, touchCall))
      for e in rest { f.apply(e) }
      try #require(f.acknowledgment != nil && !f.promptOpen && !f.turnRunning)
      return f
    }

    @Test(arguments: [proseQuestion, offerAsk])
    func anAckOfAnEarlierPromptLeavesTheReplysAskInTheInbox(_ reply: String) throws {
      let f = try turnWithAnAcknowledgedPrompt(then: [stop(6, 6, reply)])

      #expect(Attention.evaluate(session(), f, now: afterStale).state == Attention.replyVerdict(reply).state)
    }

    @Test func anAckOfAnEarlierPromptLeavesTheCardInTheInbox() throws {
      let f = try turnWithAnAcknowledgedPrompt(then: [try summaryEvent(9, 6, sessionCard), stop(7, 7, quietAsk)])

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .needsYou)
    }

    @Test func aReconciledQuestionAfterAnAcknowledgedReplyStaysInTheInbox() throws {
      var f = facts(launched + [event("UserPromptSubmit", 1, ["prompt": "go"]), stop(1, 3, "Done.")])
      try acknowledge(&f, at: 4)
      f.apply(event("reconciled", 5, ["lastReply": .string(proseQuestion), "lastActivity": 5], id: 5))

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .needsYou)
    }

    private func imported(_ reply: String) -> Event {
      event("imported", 1_000, ["lastReply": .string(reply), "lastActivity": 500, "hasReplies": true])
    }

    /// sbd marks an imported session as started, so only the launch events tell the two apart.
    @Test(arguments: [proseQuestion, offerAsk])
    func anImportedAskThatSbdNeverStartedGoesStale(_ reply: String) {
      var s = session()
      s.started = true
      let f = facts([imported(reply)])

      #expect(Attention.evaluate(s, f, now: afterStale).state == .stale)
    }

    @Test func anImportedQuestionThatSbdStartedStaysInTheInbox() {
      var s = session()
      s.started = true
      let f = facts([
        imported(proseQuestion), event("resumed", 2_000, ["trigger": "open"]), event("SessionStart", 2_001),
      ])

      #expect(Attention.evaluate(s, f, now: afterStale).state == .needsYou)
    }

    /// The input carries the offer's own verdict, so only the idle time can hold the session back.
    private func continueBlocker(idleFor idle: Int64) throws -> String? {
      let f = facts(try OpenAskShape.offer.events())
      var input = AutoContinueInput(
        session: session(), facts: f, verdict: Attention.replyVerdict(offerAsk), now: f.lastActivity + idle)
      input.live = 1
      return AutoContinue.blocker(input)
    }

    @Test func autoContinueAnswersAnOfferWithinTwoDays() throws {
      #expect(try continueBlocker(idleFor: Attention.staleAfterMs - hourMs) == nil)
    }

    @Test func autoContinueLeavesAnOfferIdleForMoreThanTwoDays() throws {
      #expect(try continueBlocker(idleFor: Attention.staleAfterMs + hourMs) != nil)
    }

    /// Whether auto-continue answers the offer at `now`, after the `ack`, `unack`, and `note` events at `events`.
    private func continues(after events: [(kind: String, t: Int64)], now: Int64) throws -> Bool {
      var f = facts(try OpenAskShape.offer.events())
      for (kind, t) in events {
        if kind == "ack" { try acknowledge(&f, at: t) } else { f.apply(event(kind, t)) }
      }
      var input = AutoContinueInput(
        session: session(), facts: f, verdict: Attention.evaluate(session(), f, now: now), now: now)
      input.live = 1
      return AutoContinue.blocker(input) == nil
    }

    private static let old = Attention.staleAfterMs + hourMs

    /// An `ack` and an `unack` say nothing about the offer, so neither restarts the 2 days. Other activity does.
    @Test(arguments: [
      (["ack"], hourMs, hourMs, true),
      (["ack"], hourMs, old, false),
      (["ack"], old, hourMs, false),
      (["ack", "unack"], old, hourMs, false),
      (["note"], old, hourMs, true),
      (["ack", "note"], old, hourMs, true),
      (["note", "ack"], old, hourMs, true),
      (["note", "ack"], old, old, false),
    ])
    func onlyActivityBesidesAnAckRestartsAutoContinuesTwoDays(
      _ kinds: [String], _ idle: Int64, _ later: Int64, _ sends: Bool
    ) throws {
      let events = kinds.enumerated().map { (kind: $1, t: idle + Int64($0)) }

      #expect(try continues(after: events, now: idle + later) == sends)
    }

    /// A host's spool can deliver an event after the `ack` with the event's own time.
    @Test func aLateEventWithAnOldTimeDoesNotCountTheAckAsActivity() throws {
      #expect(try !continues(after: [("ack", Self.old), ("note", 10)], now: Self.old + hourMs))
    }

    /// An item that doesn't show the card, such as a due pause, leaves the card unseen.
    @Test func anAckOfAnItemThatHidesTheCardLeavesTheCardInTheInbox() throws {
      var f = facts(try OpenAskShape.card.events())
      let paused = pausedSession(pauseOf(since: 4, remindAt: 5))
      try #require(Attention.evaluate(paused, f, now: 10).pauseDue != nil)

      try acknowledge(&f, paused, at: 10)

      #expect(f.acknowledgment?.item?.hasPrefix("rule:") == true)
      #expect(Attention.evaluate(session(), f, now: afterStale).state == .needsYou)
    }

    /// A reconcile can read an offer from before the `ack` whose hooks sbd missed. `lastActivity` is then the ack's.
    @Test(arguments: [(old - hourMs / 2, true), (Int64(3), false)])
    func aReconciledOfferCountsFromItsOwnTime(_ written: Int64, _ sends: Bool) throws {
      var f = facts(try OpenAskShape.question.events())
      try acknowledge(&f, at: Self.old)

      f.apply(
        event(
          "reconciled", Self.old + 1,
          [
            "lastReply": .string(offerAsk), "lastActivity": .number(Double(Self.old)),
            "transcriptActivity": .number(Double(written)),
          ], id: Self.old + 1))

      let now = Self.old + hourMs
      var input = AutoContinueInput(
        session: session(), facts: f, verdict: Attention.replyVerdict(offerAsk), now: now)
      input.live = 1
      #expect((AutoContinue.blocker(input) == nil) == sends)
    }

    /// What the session writes after the user acknowledged its item.
    enum LaterCard: String, CaseIterable, Sendable { case none, asks, asksNothing }

    /// Two cards can have the same verdict behind them, so only the ref of the card's item tells them apart.
    @Test(arguments: [true, false], LaterCard.allCases)
    func aCardAfterTheAckNeedsItsOwnAck(_ cardAtTheAck: Bool, _ later: LaterCard) throws {
      var f = facts(launched + [event("UserPromptSubmit", 1, ["prompt": "go"]), stop(1, 3, "Done.")])
      if cardAtTheAck { f.apply(try summaryEvent(8, 4, sessionCard)) }
      try acknowledge(&f, at: 10)
      try #require(shownVerdict(f, at: 11).acknowledged)

      switch later {
      case .none: break
      case .asks: f.apply(try cardAfterTheTurn(at: 20))
      case .asksNothing:
        f.apply(try cardAfterTheTurn(TriageSummary(title: "It is done", kind: .info, summary: "Done."), at: 20))
      }

      #expect(shownVerdict(f, at: 21).acknowledged == (later != .asks))
      guard later == .asks else { return }
      try acknowledge(&f, at: 30)
      #expect(shownVerdict(f, at: 31).acknowledged)
    }

    /// A paused session shows no item, so sbd records no `ack` that could cover an ask from during the pause.
    @Test(arguments: [OpenAskShape.card, .cardWithDecisions, .summary, .summaryWithDecisions])
    func anAckWhilePausedLeavesTheUnseenAsk(_ shape: OpenAskShape) throws {
      let end = 3 * Attention.staleAfterMs
      var f = facts([pausedEvent(0)] + (try shape.events()))
      try #require(shownVerdict(f, pausedSession(), at: 10).state == .waiting)

      try acknowledge(&f, pausedSession(), at: 10)
      f.apply(unpausedEvent(end))

      #expect(f.acknowledgment == nil)
      #expect(shownVerdict(f, at: end + 1).state == .needsYou)
    }

    /// The Stale rule counts an `ack` as activity, so the acknowledged offer keeps its state for 2 more days.
    @Test func anAckOfAnOldOfferStillHoldsOffStale() throws {
      var f = facts(try OpenAskShape.offer.events())
      try acknowledge(&f, at: Self.old)

      #expect(Attention.evaluate(session(), f, now: Self.old + hourMs).state == .canContinue)
    }

    /// The card that `sb summary set` records at `t` once the turn has ended.
    private func cardAfterTheTurn(_ card: TriageSummary = sessionCard, at t: Int64) throws -> Event {
      try summaryEvent(9, t, card)
    }

    /// A session whose overdue wait the user acknowledged and then cleared, with no new turn.
    private func acknowledgedWaitThenCleared() throws -> SessionFacts {
      let waiter = LeadingRule.overdueWait.session()
      var f = facts(launched + [event("UserPromptSubmit", 1, ["prompt": "go"]), stop(1, 3, "Done.")])
      try #require(Attention.evaluate(waiter, f, now: 10).overdueWaits == ["w1"])
      try acknowledge(&f, waiter, at: 10)
      try #require(f.acknowledgment?.kinds == [.wait])
      f.apply(event("wait-cleared", 20))
      return f
    }

    @Test func aCardThatArrivesAfterTheAckOfARuleStaysInTheInbox() throws {
      var f = try acknowledgedWaitThenCleared()

      f.apply(try cardAfterTheTurn(at: 30))

      let v = Attention.evaluate(session(), f, now: afterStale)
      #expect(v.state == .needsYou, "\(v.state): \(v.reason)")
      #expect(Triage.item(f, v, kind: .work)?.source == .session)
    }

    @Test func aCardThatArrivesAfterTheAckOfARuleGoesStaleOnceTheUserAcknowledgesIt() throws {
      var f = try acknowledgedWaitThenCleared()
      f.apply(try cardAfterTheTurn(at: 30))

      try acknowledge(&f, at: 40)

      #expect(Attention.evaluate(session(), f, now: 40 + Attention.staleAfterMs).state == .needsYou)
      #expect(Attention.evaluate(session(), f, now: 40 + Attention.staleAfterMs + 1).state == .stale)
    }

    @Test func aCardWithoutChoicesThatArrivesAfterTheAckOfARuleGoesStale() throws {
      var f = try acknowledgedWaitThenCleared()

      f.apply(
        try cardAfterTheTurn(TriageSummary(title: "Read the result", kind: .info, summary: "The cache works."), at: 30))

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .stale)
    }

    /// The second card replaces the one that the user acknowledged.
    @Test func aNewCardAfterTheAckOfACardStaysInTheInbox() throws {
      var f = facts(try OpenAskShape.card.events())
      try acknowledge(&f, at: 10)
      var next = sessionCard
      next.title = "Pick how to land #43"

      f.apply(try summaryEvent(12, 20, next))

      #expect(Attention.evaluate(session(), f, now: afterStale).state == .needsYou)
    }

    /// An `ack` that an older sbd recorded names no item, with or without the id of the card that it saw. It says
    /// nothing about which item the user saw, so the card comes back once.
    @Test(arguments: [true, false])
    func anAckThatNamesNoItemLeavesTheCardInTheInbox(_ namesTheCardsId: Bool) throws {
      var f = facts(try OpenAskShape.card.events())
      let v = Attention.evaluate(session(), f, now: 10)
      var ack = try #require(
        try JSON(encoding: Acknowledgment(state: v.state, reason: v.reason, head: nil, kinds: v.holdKinds)).object)
      if namesTheCardsId { ack["card"] = .number(Double(f.sessionSummaryId)) }

      f.apply(event("ack", 10, ack))

      #expect(f.acknowledgment?.at == 10)
      #expect(f.acknowledgment?.item == nil)
      #expect(!shownVerdict(f, at: 11).acknowledged)
      #expect(Attention.evaluate(session(), f, now: afterStale).state == .needsYou)
    }
  }
}

// MARK: A card on each kind of session

extension OpenAskTests {
  @Suite struct CardBySessionKind {
    /// An item that the user can acknowledge on a session of `kind`. Only a work session's Inbox shows a reply.
    private func itemFacts(_ kind: SessionKind) throws -> SessionFacts {
      try kind == .operator ? facts(opIdle + [opNotified(5)]) : facts(OpenAskShape.question.events())
    }

    /// Only a work session shows its card, so on another kind a card with choices replaces no item.
    @Test(arguments: SessionKind.allCases)
    func aCardAfterTheAckReopensOnlyASessionThatShowsIt(_ kind: SessionKind) throws {
      let s = kindSession(kind)
      var f = try itemFacts(kind)
      try acknowledge(&f, s, at: 10)
      try #require(shownVerdict(f, s, at: 11).acknowledged)

      f.apply(try summaryEvent(9, 20, sessionCard))

      #expect(shownVerdict(f, s, at: 21).acknowledged == (kind != .work))
    }

    /// The Operator has its own rules, which never give Stale.
    @Test(arguments: SessionKind.allCases.filter { $0 != .operator })
    func aCardKeepsOnlyASessionThatShowsItOutOfStale(_ kind: SessionKind) throws {
      let s = kindSession(kind)
      let f = facts(
        launched + [
          event("UserPromptSubmit", 1, ["prompt": "go"]), try summaryEvent(9, 2, sessionCard), stop(1, 3, "Done."),
        ])

      let v = Attention.evaluate(s, f, now: afterStale)

      #expect((v.state == .stale) == (kind != .work), "\(v.state): \(v.reason)")
    }
  }
}

// MARK: An overdue wait while work runs

private let recheckAt = 2 * hourMs
private let checkAt = recheckAt + 60_000
private let overdueReason = "CI on #1: still open after 2h"

/// A session whose CI wait goes overdue at `recheckAt`.
private func ciWaiter() -> Session {
  withWaits([Wait(id: "w1", kind: .ci, pr: Wait.PullRequest(number: 1), created: 0, recheck: recheckAt)])
}

/// The facts of a turn that ended with `reply`, and then `work`.
private func endedTurn(_ reply: String = "Pushed.", then work: [Event]) -> SessionFacts {
  facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, reply)] + work)
}

private func jobCount(_ count: Double, at t: Int64) -> Event { event("job", t, ["count": .number(count)]) }

/// Work of the session that runs at `checkAt`, with the words that its hold's reason gives it.
enum RunningWork: String, CaseIterable, Sendable {
  case job, unreportedJob, subagent

  var line: String {
    switch self {
    case .job: "1 background job running"
    case .unreportedJob: "claude has yet to report its background job"
    case .subagent: "1 subagent running"
    }
  }

  func events() -> [Event] {
    switch self {
    case .job: [jobCount(1, at: 3)]
    case .unreportedJob: [jobCount(1, at: 3), jobCount(0, at: checkAt - 100)]
    case .subagent: [event("SubagentStart", checkAt - 100, ["agent_id": "a1"])]
    }
  }
}

extension OpenAskTests {
  @Suite struct OverdueWaitWhileBusy {
    @Test(arguments: RunningWork.allCases)
    func runningWorkKeepsAnOverdueWaitInWaiting(_ work: RunningWork) {
      let v = Attention.evaluate(ciWaiter(), endedTurn(then: work.events()), now: checkAt)

      #expect(v.state == .waiting)
      #expect(v.reason.contains("CI on #1"), "\(v.reason)")
      #expect(v.reason.contains(work.line), "\(v.reason)")
    }

    @Test(arguments: [RecheckSettings().requestedMs + recheckAt, Attention.staleAfterMs + hourMs, 10 * Attention.dayMs])
    func aJobHoldsTheWaitForAsLongAsItRuns(_ t: Int64) {
      let v = Attention.evaluate(ciWaiter(), endedTurn(then: [jobCount(1, at: 3)]), now: t)

      #expect(v.state == .waiting, "\(v.reason)")
    }

    @Test func anOfferDoesNotLeadAnOverdueWaitWhileAJobRuns() {
      let v = Attention.evaluate(ciWaiter(), endedTurn(offerAsk, then: [jobCount(1, at: 3)]), now: checkAt)

      #expect(v.state == .waiting, "\(v.reason)")
    }

    @Test func anOverdueDeployWaitOnAMergedPRIsWaitingWhileAJobRuns() throws {
      var s = session()
      s.waits = [
        Wait(
          id: "w1", kind: .deploy, pr: Wait.PullRequest(number: 42), environment: "prod", created: 0, recheck: recheckAt
        )
      ]
      let f = try prFacts(samplePR(state: .merged), dirty: 0, then: [jobCount(1, at: 4)])

      let v = Attention.evaluate(s, f, now: checkAt)

      #expect(v.state == .waiting, "\(v.state): \(v.reason)")
    }

    /// Every Waiting verdict on a ready PR that needs a review reads Ready for review, which is outside the Inbox. The
    /// overdue wait that a job holds reads as the wait did before its recheck time.
    @Test(arguments: [hourMs, checkAt])
    func aHeldWaitOnAPRThatNeedsAReviewIsReadyForReview(_ t: Int64) throws {
      let pr = samplePR(
        reviewDecision: .reviewRequired, checks: "SUCCESS", reviewRequests: ["bob"], reviewDecisionRead: true)
      let f = try prFacts(pr, then: [jobCount(1, at: 4)])

      let v = Attention.evaluate(ciWaiter(), f, now: t)

      #expect(v.state == .readyForReview, "\(v.state): \(v.reason)")
      #expect(v.reason.contains("CI on #1"), "\(v.reason)")
      #expect(v.reason.contains(RunningWork.job.line) == (t == checkAt), "\(v.reason)")
    }

    @Test func theWaitNeedsYouOnceTheJobEnds() {
      let f = endedTurn(then: [jobCount(1, at: 3), jobCount(0, at: checkAt)])

      let v = Attention.evaluate(ciWaiter(), f, now: checkAt + Attention.jobReportMs)

      #expect(v == Verdict(state: .needsYou, reason: overdueReason))
      #expect(v.overdueWaits == ["w1"])
    }

    @Test func theWaitNeedsYouOnceTheSubagentStops() {
      let f = endedTurn(
        then: RunningWork.subagent.events() + [event("SubagentStop", checkAt - 50, ["agent_id": "a1"])])

      #expect(Attention.evaluate(ciWaiter(), f, now: checkAt) == Verdict(state: .needsYou, reason: overdueReason))
    }

    @Test func theWaitNeedsYouOnceTheSubagentGoesQuiet() {
      let f = endedTurn(
        then: [event("SubagentStart", checkAt - Attention.subagentQuietMs - 1, ["agent_id": "a1"])])

      #expect(Attention.evaluate(ciWaiter(), f, now: checkAt) == Verdict(state: .needsYou, reason: overdueReason))
    }

    @Test(arguments: RunningWork.allCases)
    func aQuestionLeadsAnOverdueWaitWhileWorkRuns(_ work: RunningWork) {
      let v = Attention.evaluate(ciWaiter(), endedTurn(proseQuestion, then: work.events()), now: checkAt)

      #expect(v.state == .needsYou)
      #expect(v.source == .reply)
      #expect(v.reason == Attention.replyVerdict(proseQuestion).reason)
    }

    /// The acknowledgment of the question does not cover the wait, which was Waiting when the user saw the item.
    @Test func anAcknowledgedQuestionComesBackWhenTheJobEndsAndTheWaitIsOverdue() throws {
      let s = ciWaiter()
      var f = endedTurn(proseQuestion, then: [jobCount(1, at: 3)])
      try acknowledge(&f, s, at: checkAt)
      try #require(shownVerdict(f, s, at: checkAt + 1).acknowledged)

      f.apply(jobCount(0, at: checkAt + 10))

      let v = shownVerdict(f, s, at: checkAt + 10 + Attention.jobReportMs)
      #expect(v.state == .needsYou)
      #expect(!v.acknowledged)
    }

    @Test(arguments: RunningWork.allCases)
    func aNotifyOutcomeNeedsYouWhileWorkRuns(_ work: RunningWork) throws {
      let notified = waitOn(.ci, pr: Wait.PullRequest(number: 2), then: .notify)
      let f = endedTurn(then: [try resolved(notified, "the checks passed", 2)] + work.events())

      let v = Attention.evaluate(ciWaiter(), f, now: checkAt)

      #expect(v == Verdict(state: .needsYou, reason: "CI on #2: the checks passed"))
    }
  }
}

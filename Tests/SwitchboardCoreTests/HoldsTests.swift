import Foundation
import Testing

@testable import SwitchboardCore

@Suite struct HoldsTests {
  let now: Int64 = 10 * Attention.dayMs

  /// A session with an open manual wait, a dependency on another session's PR, a running job, and failed checks.
  func held() -> (Session, SessionFacts) {
    var s = Session(id: "s1", name: "one", cwd: "/tmp", claudeSessionId: "u1", created: 0)
    s.waits = [Wait(id: "w1", kind: .manual, until: now + 60_000, note: "ask Alex", created: 20)]
    var f = SessionFacts()
    f.prompts = 1
    f.lastReply = "Done."
    f.lastActivity = now - 1000
    f.pr = samplePR(checks: "FAILURE")
    f.dependencies = [Dependency(via: .body, repo: "acme/widgets", number: 7, state: .open, session: "s2")]
    f.jobs = 1
    return (s, f)
  }

  @Test func listsEachHoldInTheInboxOrder() {
    let (s, f) = held()

    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })

    #expect(holds.map(\.kind) == [.wait, .dependency, .job, .pr])
  }

  @Test func theInboxAndTheBoardEachTakeTheFirstHoldTheyShow() throws {
    let (s, f) = held()
    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })
    let first = try #require(holds.first)

    #expect(Attention.rules(s, f, now: now, stateOf: { _ in nil }).reason == first.verdict?.reason)
    #expect(BoardColumn.waitingOn(holds)?.line == first.line)
  }

  @Test func theInboxSkipsAHoldWithoutAVerdict() {
    var (s, f) = held()
    s.waits = nil
    f.lastReply = "Want me to push?"

    #expect(
      Attention.rules(s, f, now: now, stateOf: { _ in nil })
        == Verdict(state: .waiting, reason: "waiting on 1 background job"))
  }

  @Test func theBoardSkipsAHoldWithoutALine() throws {
    var (s, f) = held()
    s.waits = nil
    f.waitOutcome = "CI passed"

    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })

    let first = try #require(holds.first)

    #expect(first.kind == .wait && first.line == nil)
    #expect(BoardColumn.waitingOn(holds)?.holder == .session)
  }

  @Test func aQuestionInTheLastReplyIsTheLastHold() {
    var (s, f) = held()
    s.waits = nil
    f.lastReply = "Which color do you want?"

    let holds = Attention.holds(s, f, now: now, stateOf: { _ in nil })

    #expect(holds.map(\.kind) == [.dependency, .job, .pr, .question])
  }
}

// MARK: The reply ahead of a rule that only sends

private let offerReply = "Review is done. It found 1 blocking issue and 2 nits.\n\nWant me to start on the fixes?"

/// An approved PR whose head alice approved.
private func approvedPR(checks: String?) -> PullRequest {
  readyPR(reviewDecision: .approved, verdicts: [sampleVerdict("alice", "APPROVED", on: samplePRHead)], checks: checks)
}

/// An approved PR whose checks that did not pass were all cancelled.
private func cancelledPR() -> PullRequest {
  var pr = approvedPR(checks: "FAILURE")
  pr.failedChecks = Box(FailedChecks(failed: [], onlyCancelled: true))
  return pr
}

/// A PR for each `openPR` rule whose only buttons send the session a message.
private let sendOnlyPRs: [PullRequest] = [
  samplePR(base: "haacked/parent", mergedBase: 41),
  samplePR(mergeable: .conflicting),
  samplePR(verdicts: [sampleVerdict("alice", "CHANGES_REQUESTED", on: samplePRHead)]),
  samplePR(queue: .removed),
  withDepot(samplePR(checks: "PENDING"), sampleDepot(["Django Tests Pass on Depot"])),
  approvedPR(checks: "FAILURE"),
  cancelledPR(),
]

/// A PR for each `openPR` rule with a button that does not send, or with no button.
private let otherPRs: [PullRequest] = [approvedPR(checks: "SUCCESS"), approvedPR(checks: nil)]

private let asks = [offerReply, proseQuestion]

/// The verdict of `pr`'s rule for a session whose reply asks nothing.
private func ruleVerdict(_ pr: PullRequest) throws -> Verdict {
  let v = Attention.evaluate(session(), try prFacts(pr), now: 10)
  try #require(v.source == .rule, "\(v.state): \(v.reason)")
  return v
}

private func onlySends(_ v: Verdict) -> Bool {
  !v.options.isEmpty && v.options.allSatisfy { $0.action == .send }
}

@Suite struct HoldsReplyLeads {
  @Test(arguments: sendOnlyPRs, asks)
  func aReplyThatAsksLeadsARuleThatOnlySends(_ pr: PullRequest, _ reply: String) throws {
    let rule = try ruleVerdict(pr)
    try #require(onlySends(rule), "\(rule.reason) offers \(rule.options.map(\.action))")

    let v = Attention.evaluate(session(), try prFacts(pr, reply: reply), now: 10)

    #expect(v.source == .reply)
    #expect(v.reason == Attention.replyVerdict(reply).reason)
  }

  @Test(arguments: sendOnlyPRs, asks)
  func theRuleThatTheReplyLeadsIsAlso(_ pr: PullRequest, _ reply: String) throws {
    let rule = try ruleVerdict(pr)

    let v = Attention.evaluate(session(), try prFacts(pr, reply: reply), now: 10)

    #expect(v.also == [rule])
    #expect(v.also.map(\.options) == [rule.options])
  }

  @Test(arguments: sendOnlyPRs, asks)
  func theReplyBesideARuleThatNeedsYouNeedsYou(_ pr: PullRequest, _ reply: String) throws {
    try #require(try ruleVerdict(pr).state == .needsYou)

    let v = Attention.evaluate(session(), try prFacts(pr, reply: reply), now: 10)

    #expect(v.state == .needsYou)
  }

  /// An offer alone is Can continue, which auto-continue answers.
  @Test func anOfferBesideAFailedDepotRunNeedsYou() throws {
    let replyOnly = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, offerReply)])
    let alone = Attention.evaluate(session(), replyOnly, now: 10)
    try #require(alone.state == .canContinue)
    let pr = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests"]))

    let v = Attention.evaluate(session(), try prFacts(pr, reply: offerReply), now: 10)

    #expect(v.state == .needsYou)
    #expect(v.reason == alone.reason)
  }

  @Test(arguments: asks)
  func theReplyHoldComesOnceAndBeforeThePRHold(_ reply: String) throws {
    let f = try prFacts(samplePR(mergeable: .conflicting), reply: reply)

    let kinds = Attention.holds(session(), f, now: 10, stateOf: { _ in nil }).filter { $0.verdict != nil }.map(\.kind)

    let ask: Hold.Kind = Attention.classify(reply).isQuestion ? .question : .offer
    #expect(Array(kinds.prefix(2)) == [ask, .pr])
    #expect(kinds.filter { $0 == .question || $0 == .offer }.count == 1)
  }

  /// A prompt answered the ask, and the turn that it started ended without a Stop, so the rule leads as before.
  @Test(arguments: asks)
  func anAskThatAPromptAnsweredDoesNotMove(_ reply: String) throws {
    let pr = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests"]))
    let rule = try ruleVerdict(pr)
    let f = try prFacts(
      pr, reply: reply, then: [event("UserPromptSubmit", 3, ["prompt": "Yes"]), event("idle", 4)])
    try #require(!f.turnRunning)
    try #require(f.promptSinceReply)

    let v = Attention.evaluate(session(), f, now: 10)

    #expect(v == rule)
    #expect(v.source == .rule)
    #expect(v.also.isEmpty)
  }

  @Test(arguments: otherPRs, asks)
  func aRuleWithAButtonThatDoesNotSendKeepsItsPlace(_ pr: PullRequest, _ reply: String) throws {
    let rule = try ruleVerdict(pr)
    try #require(!onlySends(rule), "\(rule.reason) offers \(rule.options.map(\.action))")

    let v = Attention.evaluate(session(), try prFacts(pr, reply: reply), now: 10)

    #expect(v == rule)
    #expect(v.source == .rule)
  }

  @Test func readyToMergeKeepsItsPlaceBesideAnOffer() throws {
    let v = Attention.evaluate(session(), try prFacts(approvedPR(checks: "SUCCESS"), reply: offerReply), now: 10)

    #expect(v.state == .readyToMerge)
  }

  @Test(arguments: asks)
  func readyToMergeStaysTheFirstHoldBesideAnAsk(_ reply: String) throws {
    let f = try prFacts(approvedPR(checks: "SUCCESS"), reply: reply)

    let kinds = Attention.holds(session(), f, now: 10, stateOf: { _ in nil }).filter { $0.verdict != nil }.map(\.kind)

    #expect(kinds.first == .pr)
    #expect(kinds.last == (Attention.classify(reply).isQuestion ? .question : .offer))
  }

  @Test func aReplyThatAsksNothingLeavesTheRuleFirst() throws {
    let pr = samplePR(mergeable: .conflicting)

    let v = Attention.evaluate(session(), try prFacts(pr, reply: "Review is done. It found 1 blocking issue."), now: 10)

    #expect(v == (try ruleVerdict(pr)))
    #expect(v.also.isEmpty)
  }
}

// MARK: The kinds of the holds that the item shows

@Suite struct HoldsVerdictKinds {
  @Test func anOfferBesideAFailedRunHasTheOfferThenThePR() throws {
    let pr = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests"]))

    let v = Attention.evaluate(session(), try prFacts(pr, reply: offerReply), now: 10)

    #expect(v.holdKinds == [.offer, .pr])
  }

  @Test func aQuestionBesideAConflictHasTheQuestionThenThePR() throws {
    let v = Attention.evaluate(session(), try prFacts(samplePR(mergeable: .conflicting), reply: proseQuestion), now: 10)

    #expect(v.holdKinds == [.question, .pr])
  }

  @Test func aRuleThatLeadsAloneHasItsKind() throws {
    let pr = withDepot(samplePR(checks: "PENDING"), sampleDepot(["tests"]))

    #expect(Attention.evaluate(session(), try prFacts(pr), now: 10).holdKinds == [.pr])
  }

  @Test func aQuestionAloneHasTheQuestion() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion)])

    #expect(Attention.evaluate(session(), f, now: 10).holdKinds == [.question])
  }

  @Test func aReplyThatAsksNothingHasNoKinds() {
    let f = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, "Done.")])

    #expect(Attention.evaluate(session(), f, now: 10).holdKinds == nil)
  }

  @Test func aPermissionPromptHasNoKinds() {
    #expect(Attention.evaluate(session(), facts(permissionTurn()), now: 10).holdKinds == nil)
  }

  @Test func aFinishedPRHasNoKinds() throws {
    let v = Attention.evaluate(session(), try prFacts(samplePR(state: .merged), dirty: 0), now: 10)
    try #require(v.state == .done, "\(v.state): \(v.reason)")

    #expect(v.holdKinds == nil)
  }
}

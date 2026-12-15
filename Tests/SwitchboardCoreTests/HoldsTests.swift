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

private let readyToMergePR = approvedPR(checks: "SUCCESS")

/// A PR for each `openPR` rule with a button that does not send, or with no button.
private let otherPRs: [PullRequest] = [readyToMergePR, approvedPR(checks: nil)]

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

// MARK: A running job or subagent ahead of a rule that only sends and of Ready to merge

/// The turn of `prFacts` ends at t = 1, so the hold of a job lasts until `busyEnd`.
private let busyEnd = 1 + RecheckSettings().requestedMs

private func jobEvent(_ t: Int64) -> Event { event("job", t, ["count": 1]) }

private func subagentEvent(_ t: Int64) -> Event { event("SubagentStart", t, ["agent_id": "a1"]) }

private let conflictingPR = samplePR(mergeable: .conflicting)

/// A PR whose rule the busy hold holds back, for each kind of rule: one that only sends, and Ready to merge.
private let heldPRs = [conflictingPR, readyToMergePR]

/// A subagent's result and another session's message, which arrive as prompts that the user did not send.
private let automatedPrompts = [
  "<task-notification>The agent finished.</task-notification>",
  "<cross-session-message from=\"s2\">The build is done.</cross-session-message>",
]

/// Running work after the turn of `prFacts` ended, with the words that the busy hold's reason gives it.
private let runningWork: [([Event], String)] = [
  ([jobEvent(3)], "1 background job running"),
  ([jobEvent(3), event("job", 4, ["count": 0])], "claude has yet to report its background job"),
  ([subagentEvent(3)], "1 subagent running"),
]

/// A Ready to merge PR whose reason fills the 200 characters that `readyToMerge` allows.
private func manyApproversPR() -> PullRequest {
  let approvals = (1...5).map {
    sampleVerdict(String(repeating: "a", count: 34) + "\($0)", "APPROVED", on: samplePRHead)
  }
  return readyPR(reviewDecision: .approved, verdicts: approvals, checks: "SUCCESS")
}

@Suite struct HoldsBusyLeads {
  @Test(arguments: sendOnlyPRs + [readyToMergePR])
  func aRunningJobLeadsTheRule(_ pr: PullRequest) throws {
    let rule = try ruleVerdict(pr)

    let v = Attention.evaluate(session(), try prFacts(pr, then: [jobEvent(3)]), now: 10)

    #expect(v == Verdict(state: .waiting, reason: "\(rule.reason); 1 background job running"))
    #expect(v.holdKinds == [.job, .pr])
    #expect(v.busyHold == .holds)
  }

  /// A dev server that runs past the hold hides neither a conflict nor a merge.
  @Test(arguments: sendOnlyPRs + [readyToMergePR])
  func theRuleLeadsAgainOnceTheHoldEnds(_ pr: PullRequest) throws {
    let rule = try ruleVerdict(pr)
    let f = try prFacts(pr, then: [jobEvent(3)])

    #expect(Attention.evaluate(session(), f, now: busyEnd - 1).state == .waiting)
    let v = Attention.evaluate(session(), f, now: busyEnd)
    #expect(v == rule)
    #expect(v.busyHold == .ended)
  }

  @Test(arguments: heldPRs)
  func aRunningSubagentLeadsTheRule(_ pr: PullRequest) throws {
    let rule = try ruleVerdict(pr)
    let f = try prFacts(pr, then: [subagentEvent(3)])

    let v = Attention.evaluate(session(), f, now: 10)

    #expect(v == Verdict(state: .waiting, reason: "\(rule.reason); 1 subagent running"))
    #expect(v.holdKinds == [.subagent, .pr])
  }

  @Test func theHoldEndsAtTheConfiguredTime() throws {
    let f = try prFacts(conflictingPR, then: [subagentEvent(3)])

    #expect(Attention.evaluate(session(), f, now: 60_000, requestedMs: 60_000).state == .waiting)
    #expect(Attention.evaluate(session(), f, now: 60_001, requestedMs: 60_000).state == .needsYou)
  }

  @Test func anOfferWaitsBesideARunningJobAndLeadsOnceTheHoldEnds() throws {
    let rule = try ruleVerdict(conflictingPR)
    let f = try prFacts(conflictingPR, reply: offerReply, then: [jobEvent(3)])

    #expect(Attention.evaluate(session(), f, now: 10).state == .waiting)
    let v = Attention.evaluate(session(), f, now: busyEnd)
    #expect(v.source == .reply)
    #expect(v.state == .needsYou)
    #expect(v.also == [rule])
  }

  /// An offer never leads Ready to merge, so Ready to merge itself leads once the hold ends.
  @Test func anOfferWaitsBesideReadyToMergeAndARunningJobUntilTheHoldEnds() throws {
    let rule = try ruleVerdict(readyToMergePR)
    let f = try prFacts(readyToMergePR, reply: offerReply, then: [jobEvent(3)])

    #expect(Attention.evaluate(session(), f, now: 10).state == .waiting)
    let v = Attention.evaluate(session(), f, now: busyEnd)
    #expect(v == rule)
    #expect(v.source == .rule)
  }

  @Test func aQuestionLeadsARunningJob() throws {
    let f = try prFacts(conflictingPR, reply: proseQuestion, then: [jobEvent(3)])

    let v = Attention.evaluate(session(), f, now: 10)

    #expect(v.source == .reply)
    #expect(v.state == .needsYou)
    #expect(v.holdKinds == [.question, .pr])
  }

  /// A prompt answered the question, and the turn that it started ended without a Stop.
  @Test(arguments: heldPRs)
  func anAnsweredQuestionWaitsBesideARunningJob(_ pr: PullRequest) throws {
    let rule = try ruleVerdict(pr)
    let f = try prFacts(
      pr, reply: proseQuestion,
      then: [jobEvent(3), event("UserPromptSubmit", 4, ["prompt": "Yes"]), event("idle", 5)])
    try #require(!f.turnRunning)
    try #require(f.promptSinceReply)

    let v = Attention.evaluate(session(), f, now: 10)

    #expect(v == Verdict(state: .waiting, reason: "\(rule.reason); 1 background job running"))
  }

  /// Any prompt after the question counts as its answer, as it does for `leadByReply`. So the busy hold applies, and
  /// Ready to merge offers no Merge while the work runs.
  @Test(arguments: heldPRs, automatedPrompts)
  func anAutomatedPromptAfterAQuestionLetsTheWorkHoldTheRule(_ pr: PullRequest, _ prompt: String) throws {
    let rule = try ruleVerdict(pr)
    let f = try prFacts(
      pr, reply: proseQuestion,
      then: [jobEvent(3), event("UserPromptSubmit", 4, ["prompt": .string(prompt)]), event("idle", 5)])
    try #require(!f.turnRunning)

    let v = Attention.evaluate(session(), f, now: 10)

    #expect(v == Verdict(state: .waiting, reason: "\(rule.reason); 1 background job running"))
    #expect(v.busyHold == .holds)
  }

  /// An automated prompt after a reply that asks no question changes nothing.
  @Test(arguments: heldPRs, automatedPrompts)
  func anAutomatedPromptAfterAReplyThatAsksNothingLeavesTheHold(_ pr: PullRequest, _ prompt: String) throws {
    let f = try prFacts(
      pr, then: [jobEvent(3), event("UserPromptSubmit", 4, ["prompt": .string(prompt)]), event("idle", 5)])

    #expect(Attention.evaluate(session(), f, now: 10).busyHold == .holds)
  }

  @Test(arguments: runningWork)
  func aReasonAtTheLengthLimitStillNamesTheWork(_ events: [Event], _ work: String) throws {
    let pr = manyApproversPR()
    let rule = try ruleVerdict(pr)
    try #require(rule.state == .readyToMerge && rule.reason.count == 200, "\(rule.state): \(rule.reason)")

    let v = Attention.evaluate(session(), try prFacts(pr, then: events), now: 10)

    #expect(v.state == .waiting)
    #expect(v.reason.hasPrefix("#42 is ready to merge, approved by "))
    #expect(v.reason.hasSuffix("; \(work)"))
    #expect(v.reason.count <= 200)
  }

  @Test(arguments: runningWork)
  func aShortReasonKeepsItsWholeTextBesideTheWork(_ events: [Event], _ work: String) throws {
    let rule = try ruleVerdict(readyToMergePR)

    let v = Attention.evaluate(session(), try prFacts(readyToMergePR, then: events), now: 10)

    #expect(v == Verdict(state: .waiting, reason: "\(rule.reason); \(work)"))
  }

  /// A Stop hook continued the turn, and the turn ended again at its last Stop.
  @Test func theLastStopStartsTheHold() throws {
    let rule = try ruleVerdict(conflictingPR)
    let f = try prFacts(conflictingPR, then: [jobEvent(3), event("Stop", 70_000, ["last_assistant_message": "Done."])])

    let v = Attention.evaluate(session(), f, now: busyEnd)

    #expect(v == Verdict(state: .waiting, reason: "\(rule.reason); 1 background job running"))
    #expect(Attention.evaluate(session(), f, now: 70_000 + RecheckSettings().requestedMs).busyHold == .ended)
  }

  @Test func aSubagentsStopDoesNotMoveTheEndOfTheHold() throws {
    let subagentStop = event("Stop", 70_000, ["agent_id": "a1", "last_assistant_message": "Done."])
    let f = try prFacts(conflictingPR, then: [jobEvent(3), subagentStop])

    #expect(f.lastTurnEnd == 1)
  }

  /// Claude Code reports the idle prompt 60 s after a Stop. The turn ended at the Stop.
  @Test func theIdlePromptDoesNotMoveTheEndOfTheHold() throws {
    let idle = event("Notification", 60_001, ["notification_type": "idle_prompt"])
    let f = try prFacts(conflictingPR, then: [jobEvent(3), idle])

    #expect(f.lastTurnEnd == 1)
    #expect(Attention.evaluate(session(), f, now: busyEnd).state == .needsYou)
  }

  @Test func aSessionWithoutATurnEndGivesTheRuleTheLead() throws {
    var f = SessionFacts()
    f.prompts = 1
    f.lastReply = "Pushed."
    f.pr = conflictingPR
    f.jobs = 1

    let v = Attention.evaluate(session(), f, now: 10)

    #expect(v == (try ruleVerdict(conflictingPR)))
    #expect(v.busyHold == nil)
  }

  /// A request on the rule decides, and after its time limit the rule comes back with the request's note, though the
  /// job still runs.
  @Test(arguments: heldPRs)
  func aRequestOnTheRuleDecidesInPlaceOfTheJob(_ pr: PullRequest) throws {
    let rule = try ruleVerdict(pr)
    var f = try prFacts(pr, then: [jobEvent(3)])
    let request = InboxRequest(rule, f, message: "Do it.", until: 50, readMs: 0)
    f.apply(event(InboxRequest.event, 4, try JSON(encoding: request).object ?? [:]))

    #expect(Attention.evaluate(session(), f, now: 20).requested)
    let v = Attention.evaluate(session(), f, now: 60)
    #expect(!v.requested)
    #expect(v.state == rule.state)
    #expect(v.reason.hasSuffix("time to recheck)"))
    #expect(v.busyHold == .ended)
  }

  @Test func aRuleThatNeitherSendsNorMergesKeepsItsPlaceBesideAJob() throws {
    let pr = approvedPR(checks: nil)
    let rule = try ruleVerdict(pr)
    try #require(!onlySends(rule) && rule.state != .readyToMerge, "\(rule.state): \(rule.reason)")

    #expect(Attention.evaluate(session(), try prFacts(pr, then: [jobEvent(3)]), now: 10) == rule)
  }

  @Test func aQuestionKeepsReadyToMergeAheadOfARunningJob() throws {
    let rule = try ruleVerdict(readyToMergePR)

    let v = Attention.evaluate(
      session(), try prFacts(readyToMergePR, reply: proseQuestion, then: [jobEvent(3)]), now: 10)

    #expect(v == rule)
    #expect(v.busyHold == nil)
  }

  /// The busy hold has no Board line, so the Board's order stays: a dependency, the job, then the PR.
  @Test func theBoardKeepsItsLine() throws {
    let stacked = Dependency(via: .stack, repo: "acme/widgets", number: 41, state: .open)
    let f = try prFacts(conflictingPR, then: [jobEvent(3), dependenciesEvent(4, [stacked])])

    let holds = Attention.holds(session(), f, now: 10, stateOf: { _ in nil })

    #expect(holds.first?.kind == .job)
    #expect(holds.first?.line == nil)
    #expect(BoardColumn.waitingOn(holds)?.line == holds.first { $0.kind == .dependency }?.line)
  }

  @Test(arguments: heldPRs)
  func theAuditFindsNoBusySendBeforeOrAfterTheHoldEnds(_ pr: PullRequest) throws {
    let f = try prFacts(pr, then: [jobEvent(3)])

    #expect(auditChecks(f, now: 10).isEmpty)
    // The Board's holder beside the job's line is D6, which Stage 4 fixes.
    #expect(!auditChecks(f, now: busyEnd).contains(.sendWhileBusy))
  }

  /// The hold takes the rule's item and its buttons out of the Inbox, and the end of the hold brings them back.
  @Test(arguments: heldPRs)
  func theRulesItemLeavesTheInboxUntilTheHoldEnds(_ pr: PullRequest) throws {
    let rule = try ruleVerdict(pr)
    let f = try prFacts(pr, then: [jobEvent(3)])

    var held = auditSummary(f, now: busyEnd - 1)
    held.pr?.mergeMethod = f.mergeMethod
    #expect(held.triage == nil)
    #expect(!held.canMerge)
    var ended = auditSummary(f, now: busyEnd)
    ended.pr?.mergeMethod = f.mergeMethod
    #expect(ended.triage?.options.map(\.action) == rule.options.map(\.action))
    #expect(ended.canMerge == (rule.state == .readyToMerge))
  }
}

// MARK: A question ahead of a wait and of a PR that waits

private func dateWait() -> Session {
  var s = session()
  s.waits = [Wait(id: "w1", kind: .date, until: 100 * Attention.dayMs, note: "check the recalc", created: 0)]
  return s
}

private func asked(_ reply: String) -> SessionFacts {
  facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, reply)])
}

private func inMergeQueue() -> PullRequest {
  var pr = approvedPR(checks: "SUCCESS")
  pr.inMergeQueue = true
  return pr
}

/// An approved PR in the merge queue, and one whose checks run.
private let waitingPRs: [PullRequest] = [inMergeQueue(), approvedPR(checks: "PENDING")]

@Suite struct HoldsQuestionLeadsWaits {
  @Test func aQuestionLeadsAnOpenWait() throws {
    let s = dateWait()
    let wait = Attention.evaluate(s, asked("Pushed."), now: 10)
    try #require(wait.state == .waiting)

    let v = Attention.evaluate(s, asked(proseQuestion), now: 10)

    #expect(v.source == .reply)
    #expect(v.state == .needsYou)
    #expect(v.also == [wait])
    // A Waiting hold's kind stays out, so an acknowledgment doesn't cover it once it needs you.
    #expect(v.holdKinds == [.question])
  }

  /// A stack base whose turn runs keeps the conflict behind it, so the question doesn't offer the conflict's button.
  @Test func aQuestionAheadOfAWaitLeavesAConflictBehindItsWorkingBase() throws {
    let base = Dependency(via: .stack, repo: "acme/widgets", number: 41, state: .open, session: "base")
    let f = try prFacts(conflictingPR, reply: proseQuestion, then: [dependenciesEvent(3, [base])])

    let v = Attention.evaluate(dateWait(), f, now: 10, stateOf: { $0 == "base" ? .working : nil })

    #expect(v.source == .reply)
    #expect(v.also.count == 1)
    #expect(v.also.allSatisfy { $0.options.isEmpty })
  }

  /// A closed base needs the user, so the failed checks after it still join the question and its acknowledgment.
  @Test func aQuestionAheadOfAWaitKeepsFailedChecksPastAClosedBase() throws {
    let base = Dependency(via: .stack, repo: "acme/widgets", number: 41, state: .closed)
    let f = try prFacts(approvedPR(checks: "FAILURE"), reply: proseQuestion, then: [dependenciesEvent(3, [base])])

    let v = Attention.evaluate(dateWait(), f, now: 10)

    #expect(v.source == .reply)
    #expect(v.holdKinds == [.question, .pr])
  }

  /// The wait adds its callout and leaves the ask's lone option as the main one.
  @Test func aWaitBesideTheQuestionKeepsItsMainOption() throws {
    let confirmed: JSON = ["label": "Deployment confirmed", "message": "It's deployed.", "recommended": false]
    var f = asked(proseQuestion)
    f.apply(triageEvent(1, options: [confirmed]))

    let item = try #require(Triage.item(f, Attention.evaluate(dateWait(), f, now: 10), kind: .work))

    #expect(item.callouts.count == 1)
    #expect(item.primary?.label == "Deployment confirmed")
    #expect(!item.besideAsk)
  }

  @Test func theQuestionIsTheFirstHold() {
    let kinds = Attention.holds(dateWait(), asked(proseQuestion), now: 10, stateOf: { _ in nil }).map(\.kind)

    #expect(kinds == [.question, .wait])
  }

  @Test func anOfferWaitsBehindAnOpenWait() {
    let s = dateWait()

    let v = Attention.evaluate(s, asked(offerReply), now: 10)

    #expect(v.state == .waiting)
    #expect(v.source == .rule)
  }

  @Test func aQuestionThatAPromptAnsweredWaitsBehindAnOpenWait() {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion),
      event("UserPromptSubmit", 2, ["prompt": "Postgres"]), event("idle", 3),
    ])

    #expect(Attention.evaluate(dateWait(), f, now: 10).state == .waiting)
  }

  /// An overdue wait already needs you, and its item lists the overdue waits.
  @Test func anOverdueWaitKeepsTheLead() {
    var s = session()
    var wait = Wait(id: "w1", kind: .ci, note: "CI on #42", created: 0)
    wait.recheck = 5
    s.waits = [wait]

    let v = Attention.evaluate(s, asked(proseQuestion), now: 10)

    #expect(v.state == .needsYou)
    #expect(v.overdueWaits == ["w1"])
  }

  @Test(arguments: waitingPRs)
  func aQuestionLeadsAPRThatWaits(_ pr: PullRequest) throws {
    let rule = try #require(Attention.openPR(try prFacts(pr)))
    try #require(rule.state == .waiting, "\(rule.state): \(rule.reason)")

    let v = Attention.evaluate(session(), try prFacts(pr, reply: proseQuestion), now: 10)

    #expect(v.source == .reply)
    #expect(v.state == .needsYou)
    #expect(v.also == [rule])
  }

  @Test(arguments: waitingPRs)
  func anOfferWaitsBehindAPRThatWaits(_ pr: PullRequest) throws {
    let rule = Attention.evaluate(session(), try prFacts(pr), now: 10)

    #expect(Attention.evaluate(session(), try prFacts(pr, reply: offerReply), now: 10) == rule)
  }

  @Test func aQuestionLeadsAWaitAndAPRThatOnlySends() throws {
    let f = try prFacts(conflictingPR, reply: proseQuestion)

    let v = Attention.evaluate(dateWait(), f, now: 10)

    #expect(v.holdKinds == [.question, .pr])
    #expect(v.also.count == 2)
    #expect(v.also.last == (try ruleVerdict(conflictingPR)))
  }

  /// The acknowledgment leaves out the running checks, so their failure brings the item back.
  @Test func anAcknowledgedQuestionComesBackWhenTheChecksThatItWaitedOnFail() throws {
    var f = try prFacts(approvedPR(checks: "PENDING"), reply: proseQuestion)
    let seen = Attention.evaluate(session(), f, now: 10)
    try #require(seen.state == .needsYou)
    f.apply(event("ack", 11, try JSON(encoding: Acknowledgment(seen, f)).object ?? [:]))
    try #require(auditSummary(f, now: 12).acknowledged == true)

    f.apply(try prEvent(13, approvedPR(checks: "FAILURE")))

    #expect(auditSummary(f, now: 14).acknowledged != true)
  }

  @Test func anAcknowledgedQuestionComesBackWhenTheWaitGoesOverdue() throws {
    var s = session()
    var wait = Wait(id: "w1", kind: .ci, note: "CI on #42", created: 0)
    wait.recheck = 100
    s.waits = [wait]
    var f = asked(proseQuestion)
    let seen = Attention.evaluate(s, f, now: 10)
    try #require(seen.state == .needsYou)
    f.apply(event("ack", 11, try JSON(encoding: Acknowledgment(seen, f)).object ?? [:]))
    try #require(auditSummary(f, session: s, now: 12).acknowledged == true)

    #expect(auditSummary(f, session: s, now: 100).acknowledged != true)
  }

  @Test func theItemLeadsWithTheQuestionAndShowsTheWait() throws {
    let s = dateWait()
    let f = asked(proseQuestion)
    let v = Attention.evaluate(s, f, now: 10)

    let item = try #require(Triage.item(f, v, kind: s.kind))

    #expect(item.source != .rule)
    #expect(item.callouts.first?.kind == .info)
  }
}

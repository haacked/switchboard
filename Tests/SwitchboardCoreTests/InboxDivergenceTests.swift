import Foundation
import Testing

@testable import SwitchboardCore

// Each test builds one way that an Inbox item disagrees with its session, from the plan `inbox-status-alignment.md`
// in the notes repo. A `withKnownIssue` block holds what a later stage of that plan fixes. That stage removes the
// block, because Swift Testing fails a known issue that no longer occurs.

private let reviewReply = "Review is done. It found 1 blocking issue and 2 nits.\n\nWant me to start on the fixes?"
private let cohortQuestion =
  "The read change is deployed.\n\nCould you open the cohort page and check whether it lists anyone?"
private let stackBase = Dependency(via: .stack, repo: "acme/widgets", number: 41, state: .open)

private func depotPR(_ jobs: [String] = ["Validate migrations", "Django Tests Pass on Depot"]) -> PullRequest {
  withDepot(samplePR(checks: "PENDING"), sampleDepot(jobs))
}

private func changesRequestedPR() -> PullRequest {
  samplePR(
    reviewDecision: .changesRequested, verdicts: [sampleVerdict("review-bot", "CHANGES_REQUESTED")], checks: "SUCCESS",
    reviewDecisionRead: true)
}

/// A session that finished a review and offered to start on the fixes. Its stacked PR waits on #41, and its Depot
/// run failed.
private func reviewDoneOnAFailedStackedPR() throws -> SessionFacts {
  try prFacts(depotPR(), reply: reviewReply, then: [dependenciesEvent(3, [stackBase])])
}

private func summaryText(_ item: TriageItem) -> String {
  ([item.title, item.summary] + item.callouts.map(\.title)).joined(separator: "\n")
}

@Suite struct InboxDivergenceTests {
  @Test func theSessionsOfferLeadsTheItemOverAFailedDepotRun() throws {
    let f = try reviewDoneOnAFailedStackedPR()
    let built = try #require(item(f, now: 10))
    #expect(summaryText(built).contains("Want me to start on the fixes?"))
    #expect(built.source != .rule)
    #expect(built.kind == .approval)
    #expect(!auditChecks(f).contains(.mixedButtons))
  }

  @Test func aRuleItemSaysWhatTheLastTurnFound() throws {
    let f = try prFacts(depotPR(), reply: "Review is done. It found 1 blocking issue and 2 nits.")
    #expect(!auditChecks(f).contains(.summaryRepeatsTitle))
  }

  @Test func theBoardLineNamesTheHoldThatTheInboxNames() throws {
    let f = try reviewDoneOnAFailedStackedPR()
    #expect(auditSummary(f).state == .needsYou)
    withKnownIssue("D5, D6: Stage 4 takes the Board line from the first hold") {
      #expect(!auditChecks(f).contains(.boardLine))
    }
  }

  @Test func aSessionThatRunsAJobOnARequestedChangeWaits() throws {
    let f = try prFacts(
      changesRequestedPR(), reply: "Fixes 1 and 2 are in. The regression suites are running.",
      then: [event("job", 3, ["count": 1])])
    withKnownIssue("D7, D8: Stage 3 puts a running job above the rules that message the session") {
      #expect(Attention.evaluate(session(), f, now: 10).state == .waiting)
      #expect(!auditChecks(f).contains(.sendWhileBusy))
    }
  }

  @Test func aQuestionShowsWhileAWaitIsOpen() throws {
    let s = session(wait: "check the recalc tomorrow")
    let asked = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, cohortQuestion)])
    withKnownIssue("D9: Stage 3 puts a question above an open wait") {
      #expect(Attention.evaluate(s, asked, now: 10).state == .needsYou)
      #expect(!auditChecks(asked, session: s).contains(.unansweredQuestion))
    }
    let approved = readyPR(
      reviewDecision: .approved, verdicts: [sampleVerdict("alice", "APPROVED", on: samplePRHead)], checks: "PENDING")
    let underChecks = try prFacts(approved, reply: cohortQuestion)
    withKnownIssue("D9: Stage 3 puts a question above an approved PR whose checks run") {
      #expect(Attention.evaluate(session(), underChecks, now: 10).state == .needsYou)
    }
    let offered = facts([event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, "Pushed.\n\nWant me to merge it?")])
    #expect(Attention.evaluate(s, offered, now: 10).state == .waiting)
  }

  @Test func aQuestionThatAPromptAnsweredIsNotAFinding() {
    let s = session(wait: "the deploy")
    let interrupted = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion),
      event("UserPromptSubmit", 2, ["prompt": "Postgres"]), event("idle", 3),
    ])
    #expect(auditSummary(interrupted, session: s).state == .waiting)
    #expect(auditChecks(interrupted, session: s).isEmpty)
    let jobReport = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion),
      event("UserPromptSubmit", 2, ["prompt": "<task-notification>the job ended</task-notification>"]),
      event("idle", 3),
    ])
    #expect(auditChecks(jobReport, session: s) == [.unansweredQuestion])
    let peer = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion),
      event("UserPromptSubmit", 2, ["prompt": .string(peerMessage)]), event("idle", 3),
    ])
    #expect(auditChecks(peer, session: s) == [.unansweredQuestion])
  }

  @Test func aJobReportTurnKeepsTheQuestionBeforeIt() throws {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion),
      event("UserPromptSubmit", 2, ["prompt": "<task-notification>the job ended</task-notification>"]),
      stop(3, 3, "The tests passed."),
    ])
    let built = try #require(item(f, now: 10))
    withKnownIssue("D10: Stage 5 keeps the ask across a job-report turn") {
      #expect(summaryText(built).contains("Which database should I use"))
    }
  }

  @Test func aSummaryWrittenBeforeThePRChangedSaysSo() throws {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), try prEvent(1, samplePR(checks: "PENDING")),
      stop(1, 2, "Pushed. CI is running.\n\nWant me to merge it when CI is green?"),
      triageEvent(1, seen: TriageSeen(pr: PRSummary(samplePR(checks: "PENDING")).line)),
      try prEvent(101, samplePR(checks: "FAILURE")),
    ])
    let built = try #require(item(f, now: 200))
    try #require(built.source == .summary)
    #expect(built.callouts.contains { $0.title.hasPrefix("PR changed since this summary") })
  }

  @Test func theTurnsSummaryStaysWhenARuleStartsToMatch() throws {
    let f = facts([
      event("UserPromptSubmit", 0, ["prompt": "go"]), stop(1, 1, proseQuestion), triageEvent(1),
      try prEvent(101, depotPR()),
    ])
    let built = try #require(item(f, now: 200))
    #expect(built.summary == "It asks which one.")
  }

  @Test func anAcknowledgmentOutlastsAChangedCountInTheSameHold() throws {
    var f = try prFacts(depotPR(["tests"]))
    let seen = Attention.evaluate(session(), f, now: 10)
    try #require(seen.reason.hasPrefix("fix Depot CI on #42"))
    f.apply(event("ack", 11, try JSON(encoding: Acknowledgment(seen, f)).object ?? [:]))
    #expect(auditSummary(f, now: 12).acknowledged == true)
    f.apply(try prEvent(13, depotPR(["tests", "lint"])))
    #expect(auditSummary(f, now: 14).acknowledged == true)
  }

  @Test func aPausedSessionShowsItsPauseOnTheBoard() throws {
    var s = session()
    s.pause = pauseOf()
    let inReview = samplePR(
      reviewDecision: .reviewRequired, checks: "SUCCESS", reviewRequests: ["alice"], reviewDecisionRead: true)
    let f = try prFacts(inReview)
    #expect(auditSummary(f, session: s).state == .waiting)
    withKnownIssue("D17: Stage 4 places a paused session by its pause") {
      #expect(auditSummary(f, session: s).board?.column == .waiting)
      #expect(!auditChecks(f, session: s).contains(.pausedColumn))
    }
  }

  /// Each session here has parts that agree today. A later stage that breaks one of them fails this test.
  @Test func theAuditFindsNothingInAConsistentSession() throws {
    let prompt = event("UserPromptSubmit", 0, ["prompt": "go"])
    #expect(auditChecks(facts([])).isEmpty)
    #expect(auditChecks(facts([prompt])).isEmpty)
    #expect(auditChecks(facts([prompt, stop(1, 1, proseQuestion)])).isEmpty)
    #expect(auditChecks(facts([prompt, stop(1, 1, "Pushed.\n\nWant me to merge it?")])).isEmpty)
    #expect(auditChecks(facts([prompt, stop(1, 1, "Pushed.")])).isEmpty)
    #expect(auditChecks(facts([prompt, stop(1, 1, "Pushed.")]), session: session(done: true)).isEmpty)
    #expect(auditChecks(facts([prompt, stop(1, 1, "Pushed.")]), session: session(wait: "the deploy")).isEmpty)
    let inReview = samplePR(
      reviewDecision: .reviewRequired, checks: "SUCCESS", reviewRequests: ["alice"], reviewDecisionRead: true)
    #expect(auditChecks(try prFacts(inReview)).isEmpty)
    #expect(auditChecks(try prFacts(depotPR(), reply: reviewReply)).isEmpty)
    #expect(auditChecks(try prFacts(depotPR(), reply: "Review is done. It found 1 blocking issue.")).isEmpty)
    #expect(auditChecks(try prFacts(samplePR(mergeable: .conflicting), reply: proseQuestion)).isEmpty)
    #expect(auditChecks(try prFacts(changesRequestedPR(), reply: reviewReply)).isEmpty)
  }
}

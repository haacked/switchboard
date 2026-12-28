import Foundation
import Testing

@testable import SwitchboardCore

/// The suites nest under one name, so `--filter PRFactsStage6Tests` runs them all.
@Suite struct PRFactsStage6Tests {}

private let now: Int64 = 10
private let olderCommit = "older1"

private func evaluate(_ f: SessionFacts) -> Verdict { Attention.evaluate(session(), f, now: now) }

/// Every piece of text that an item built from the verdict shows: the reason, each callout, and each option.
/// `Verdict`'s `==` compares only the state and the reason, so a check of the whole item compares this text.
private func shownText(_ v: Verdict) -> String {
  ([v.reason] + v.callouts.flatMap { [$0.title, $0.body] }
    + v.options.flatMap { [$0.label, $0.message ?? "", $0.detail ?? ""] })
    .joined(separator: "\n")
}

// MARK: - Approval commit

extension PRFactsStage6Tests {
  /// A rule or card that names approvers says so when every approval is on a commit older than the head. The case is
  /// PostHog/posthog-js #6014, which read "approved by dustinbyrne" after new pushes.
  @Suite struct ApprovalCommit {
    static func approvedOnOlderCommit(_ login: String = "dustinbyrne") -> Review {
      sampleVerdict(login, "APPROVED", on: olderCommit)
    }

    @Test func theStatusParseKeepsTheCommitOfEachApproval() throws {
      let node = try editedNode(
        18303,
        [
          "latestOpinionatedReviews": [
            "nodes": [
              [
                "author": ["__typename": "User", "login": "dustinbyrne"], "state": "APPROVED",
                "submittedAt": "2026-12-01T00:00:00Z", "commit": ["oid": .string(olderCommit)],
              ]
            ]
          ]
        ])

      let pr = try #require(GitHub.parsePR(node)).pr

      #expect(pr.verdicts.map(\.commit) == [olderCommit])
    }

    @Test func theNamedCaseSaysTheApprovalIsOnAnOlderCommit() throws {
      let pr = samplePR(reviewDecision: .approved, verdicts: [Self.approvedOnOlderCommit()])

      let v = evaluate(try prFacts(pr))

      #expect(v.reason.contains("dustinbyrne"))
      #expect(v.reason.contains("older commit"))
    }

    /// Each reason of the approved rule that names the approvers. A short login keeps each reason under the
    /// 70-character cut, so the cut can't hide the words.
    enum Blocker: String, CaseIterable, Sendable {
      case noChecks, checksFailed, base, unrecognizedChecks, reviewRequested, decisionUnread

      func apply(_ pr: inout PullRequest) {
        switch self {
        case .noChecks: pr.checks = nil
        case .checksFailed: pr.checks = "FAILURE"
        case .base: pr.base = "release"
        case .unrecognizedChecks: pr.checks = "NEUTRAL"
        case .reviewRequested:
          pr.reviewDecision = nil
          pr.reviewRequests = ["bob"]
        case .decisionUnread:
          pr.reviewDecision = nil
          pr.reviewDecisionRead = nil
        }
      }
    }

    static func approvedPR(_ verdicts: [Review], _ blocker: Blocker) -> PullRequest {
      var pr = readyPR(reviewDecision: .approved, verdicts: verdicts)
      blocker.apply(&pr)
      return pr
    }

    @Test(arguments: Blocker.allCases)
    func everyApprovedRuleReasonSaysTheApprovalIsOnAnOlderCommit(_ blocker: Blocker) throws {
      let v = evaluate(try prFacts(Self.approvedPR([Self.approvedOnOlderCommit("ann")], blocker)))

      #expect(v.reason.contains("ann"))
      #expect(v.reason.contains("older commit"))
    }

    @Test(arguments: Blocker.allCases)
    func anApprovalOnTheHeadKeepsTodaysReason(_ blocker: Blocker) throws {
      let onHead = Self.approvedPR([sampleVerdict("ann", "APPROVED", on: samplePRHead)], blocker)
      let withoutCommit = Self.approvedPR([sampleVerdict("ann", "APPROVED")], blocker)

      #expect(evaluate(try prFacts(onHead)) == evaluate(try prFacts(withoutCommit)))
      #expect(!evaluate(try prFacts(onHead)).reason.contains("older commit"))
    }

    /// One approval on the head means that not every approval is older, so the reason names the approvers as today.
    @Test func oneApprovalOnTheHeadAmongOlderOnesKeepsTodaysReason() throws {
      let pr = samplePR(
        reviewDecision: .approved,
        verdicts: [sampleVerdict("ann", "APPROVED", on: samplePRHead), Self.approvedOnOlderCommit("bob")])

      #expect(
        evaluate(try prFacts(pr)) == Verdict(state: .needsYou, reason: "no checks ran on #42; approved by ann and bob"))
    }

    /// A verdict without a commit counts as on the head, because sbd can't show that it is older.
    @Test func anApprovalWithoutACommitIsNotCalledOlder() throws {
      let pr = samplePR(reviewDecision: .approved, verdicts: [sampleVerdict("ann", "APPROVED")])

      #expect(evaluate(try prFacts(pr)) == Verdict(state: .needsYou, reason: "no checks ran on #42; approved by ann"))
    }

    @Test func anOlderApprovalBesideOneWithoutACommitIsNotCalledOlder() throws {
      let pr = samplePR(
        reviewDecision: .approved, verdicts: [sampleVerdict("ann", "APPROVED"), Self.approvedOnOlderCommit("bob")])

      #expect(!evaluate(try prFacts(pr)).reason.contains("older commit"))
    }

    /// An older change request is not an approval, so it doesn't make the approvals look older.
    @Test func anOlderChangeRequestDoesNotMakeAHeadApprovalOlder() throws {
      let pr = samplePR(
        reviewDecision: .approved,
        verdicts: [
          sampleVerdict("ann", "APPROVED", on: samplePRHead),
          sampleVerdict("carol", "CHANGES_REQUESTED", on: olderCommit),
        ])

      #expect(!evaluate(try prFacts(pr)).reason.contains("older commit"))
    }

    @Test func noApproverKeepsTodaysReason() throws {
      #expect(
        evaluate(try prFacts(samplePR(reviewDecision: .approved)))
          == Verdict(state: .needsYou, reason: "no checks ran on #42"))
    }

    @Test func theReadyToMergeReasonSaysTheApprovalIsOnAnOlderCommit() throws {
      let pr = readyPR(reviewDecision: .approved, verdicts: [Self.approvedOnOlderCommit()])

      let v = evaluate(try prFacts(pr))

      #expect(v.state == .readyToMerge)
      #expect(v.reason.contains("dustinbyrne"))
      #expect(v.reason.contains("older commit"))
    }

    @Test func theMergeCardSummarySaysTheApprovalIsOnAnOlderCommit() throws {
      let pr = readyPR(reviewDecision: .approved, verdicts: [Self.approvedOnOlderCommit()])

      let summary = try #require(evaluate(try prFacts(pr)).summary)

      #expect(summary.contains("dustinbyrne"))
      #expect(summary.contains("older commit"))
    }

    @Test func theMergeCardSummaryOfAHeadApprovalKeepsTodaysWords() throws {
      let pr = readyPR(reviewDecision: .approved, verdicts: [sampleVerdict("ann", "APPROVED", on: samplePRHead)])

      let summary = try #require(evaluate(try prFacts(pr)).summary)

      #expect(summary.contains("Approved by ann."))
    }

    @Test func theReadyForReviewLineSaysTheApprovalIsOnAnOlderCommit() throws {
      var pr = samplePR(
        reviewDecision: .reviewRequired, verdicts: [Self.approvedOnOlderCommit("ann")], checks: "SUCCESS",
        reviewRequests: ["bob"], reviewDecisionRead: true)
      pr.title = "Fix"

      let v = evaluate(try prFacts(pr))

      #expect(v.state == .readyForReview)
      #expect(v.reason.contains("older commit"))
    }

    @Test func theReadyForReviewLineOfAHeadApprovalKeepsTodaysWords() throws {
      var pr = samplePR(
        reviewDecision: .reviewRequired, verdicts: [sampleVerdict("ann", "APPROVED", on: samplePRHead)],
        checks: "SUCCESS", reviewRequests: ["bob"], reviewDecisionRead: true)
      pr.title = "Fix"

      #expect(
        evaluate(try prFacts(pr))
          == Verdict(
            state: .readyForReview,
            reason: "#42 Fix; review required; approved by ann; review requested from bob, checks success"))
    }
  }
}

// MARK: - Failing checks by name and conclusion

/// The PR with the failed checks that the poller read at its head.
private func withFailedChecks(_ pr: PullRequest, _ read: FailedChecks?) -> PullRequest {
  var pr = pr
  pr.failedChecks = read.map(Box.init)
  return pr
}

/// One node of a `GitHub.failedChecksQuery` response: the counts of the head commit's check runs and statuses by
/// state, and the failed runs that the suites list.
private func failedChecksNode(
  rollup: String = "FAILURE", runs: [(String, Int)] = [], statuses: [(String, Int)] = [], failed: [JSON] = []
) -> JSON {
  func counts(_ pairs: [(String, Int)]) -> JSON {
    .array(pairs.map { ["state": .string($0.0), "count": .number(Double($0.1))] })
  }
  let commit: JSON = [
    "oid": .string(samplePRHead),
    "statusCheckRollup": [
      "state": .string(rollup),
      "contexts": ["checkRunCountsByState": counts(runs), "statusContextCountsByState": counts(statuses)],
    ],
    "checkSuites": ["nodes": [["checkRuns": ["nodes": .array(failed)]]]],
  ]
  return ["id": "PR_42", "commits": ["nodes": [["commit": commit]]]]
}

private func failedRun(_ name: String, _ conclusion: String, required: Bool) -> JSON {
  ["name": .string(name), "conclusion": .string(conclusion), "isRequired": .bool(required)]
}

/// The check runs and statuses that the counts stand for, as `ChecksRollup(contexts:)` reads them.
private func contexts(runs: [(String, Int)], statuses: [(String, Int)]) -> [JSON] {
  runs.flatMap { state, n in
    Array(repeating: ["status": "COMPLETED", "conclusion": .string(state)] as JSON, count: n)
  } + statuses.flatMap { state, n in Array(repeating: ["state": .string(state)] as JSON, count: n) }
}

extension PRFactsStage6Tests {
  /// The poller records each non-passing check's name and conclusion.
  @Suite struct FailedChecksParse {
    /// PostHog/posthog #145854: "Frontend Tests Pass", which the base branch requires, failed after "Frontend
    /// typechecking".
    @Test func theReadRecordsEachFailedRunByNameConclusionAndRequirement() throws {
      let node = failedChecksNode(
        runs: [("SUCCESS", 40), ("FAILURE", 2)],
        failed: [
          failedRun("Frontend typechecking", "FAILURE", required: false),
          failedRun("Frontend Tests Pass", "FAILURE", required: true),
        ])

      let read = try #require(GitHub.parseFailedChecks([node])).read

      #expect(
        read.failed == [
          FailedCheck(name: "Frontend typechecking", conclusion: "FAILURE", required: false),
          FailedCheck(name: "Frontend Tests Pass", conclusion: "FAILURE", required: true),
        ])
    }

    @Test func aNodeWithoutTheCountsIsNotARead() {
      let node: JSON = [
        "id": "PR_42",
        "commits": ["nodes": [["commit": ["oid": .string(samplePRHead), "statusCheckRollup": ["state": "FAILURE"]]]]],
      ]

      #expect(GitHub.parseFailedChecks([node]) == nil)
    }

    struct Counts: Sendable, CustomTestStringConvertible {
      let testDescription: String
      let runs: [(String, Int)]
      let statuses: [(String, Int)]
      let onlyCancelled: Bool
    }

    static let counts: [Counts] = [
      Counts(
        testDescription: "only cancelled runs", runs: [("CANCELLED", 2), ("SUCCESS", 10)], statuses: [],
        onlyCancelled: true),
      Counts(
        testDescription: "cancelled, neutral, and skipped runs",
        runs: [("CANCELLED", 1), ("NEUTRAL", 1), ("SKIPPED", 1)], statuses: [("SUCCESS", 1)], onlyCancelled: true),
      Counts(
        testDescription: "a cancelled run and a failed one", runs: [("CANCELLED", 1), ("FAILURE", 1)],
        statuses: [], onlyCancelled: false),
      Counts(
        testDescription: "a cancelled run and a timed-out one", runs: [("CANCELLED", 1), ("TIMED_OUT", 1)],
        statuses: [], onlyCancelled: false),
      Counts(
        testDescription: "a cancelled run and a stale one", runs: [("CANCELLED", 1), ("STALE", 1)],
        statuses: [], onlyCancelled: false),
      Counts(
        testDescription: "a cancelled run and one that failed to start",
        runs: [("CANCELLED", 1), ("STARTUP_FAILURE", 1)], statuses: [], onlyCancelled: false),
      Counts(
        testDescription: "a cancelled run and one that needs action",
        runs: [("CANCELLED", 1), ("ACTION_REQUIRED", 1)], statuses: [], onlyCancelled: false),
      Counts(
        testDescription: "a cancelled run and a status in error", runs: [("CANCELLED", 1)],
        statuses: [("ERROR", 1)], onlyCancelled: false),
      Counts(
        testDescription: "a cancelled run and a failed status", runs: [("CANCELLED", 1)],
        statuses: [("FAILURE", 1)], onlyCancelled: false),
      Counts(
        testDescription: "a failed status and no cancelled run", runs: [("SUCCESS", 3)],
        statuses: [("FAILURE", 1)], onlyCancelled: false),
      Counts(testDescription: "no counts", runs: [], statuses: [], onlyCancelled: false),
      Counts(
        testDescription: "a zero count of cancelled runs", runs: [("CANCELLED", 0), ("SUCCESS", 2)],
        statuses: [], onlyCancelled: false),
    ]

    @Test(arguments: FailedChecksParse.counts)
    func theReadSaysWhetherOnlyCancelledRunsFailedTheRollup(_ counts: Counts) throws {
      let node = failedChecksNode(runs: counts.runs, statuses: counts.statuses)

      #expect(try #require(GitHub.parseFailedChecks([node])).read.onlyCancelled == counts.onlyCancelled)
    }

    /// The counts and the rollup of the same checks agree: only cancelled runs failed the rollup exactly when a run
    /// was cancelled and `ChecksRollup(contexts:)` passes the other checks.
    @Test(arguments: FailedChecksParse.counts)
    func theCountsAgreeWithTheRollupOfTheSameChecks(_ counts: Counts) throws {
      let cancelled = counts.runs.contains { $0.0 == "CANCELLED" && $0.1 > 0 }
      let others = contexts(runs: counts.runs.filter { $0.0 != "CANCELLED" }, statuses: counts.statuses)
      let expected = cancelled && ChecksRollup(contexts: others) != .failed

      let node = failedChecksNode(runs: counts.runs, statuses: counts.statuses)

      #expect(try #require(GitHub.parseFailedChecks([node])).read.onlyCancelled == expected)
    }
  }

  /// `PRCrossCheck` does not call a PR's checks failed when every non-passing check is cancelled
  /// (PostHog/posthog #146117).
  @Suite struct FailedChecksCrossCheck {
    static func approved(_ read: FailedChecks?) -> PullRequest {
      withFailedChecks(samplePR(reviewDecision: .approved, checks: "FAILURE"), read)
    }

    static let onlyCancelled = FailedChecks(failed: [], onlyCancelled: true)

    @Test func everyNonPassingCheckCancelledIsNotFailedChecks() {
      #expect(!Self.approved(Self.onlyCancelled).blockers.contains("checks failed"))
    }

    @Test func aSummaryOfAPRWhoseEveryNonPassingCheckIsCancelledIsNotFailedChecks() {
      #expect(!PRSummary(Self.approved(Self.onlyCancelled)).blockers.contains("checks failed"))
    }

    static let stillFailed: [Named<FailedChecks?>] = [
      Named(
        "a failed run",
        FailedChecks(
          failed: [FailedCheck(name: "Lint", conclusion: "FAILURE", required: true)],
          onlyCancelled: false)),
      // A list that the read's pages cut short names no run. The counts still say that a run failed.
      Named("no run named and not only cancelled", FailedChecks(failed: [], onlyCancelled: false)),
      Named("an unread list", nil),
    ]

    @Test(arguments: FailedChecksCrossCheck.stillFailed)
    func checksStayFailedUnlessEveryNonPassingCheckIsCancelled(_ read: Named<FailedChecks?>) {
      #expect(Self.approved(read.value).blockers.contains("checks failed"))
    }

    static let all: [Named<FailedChecks?>] = stillFailed + [Named<FailedChecks?>("only cancelled runs", onlyCancelled)]

    /// A PR's own blockers and those of its summary feed the same cross-check, for the session's own PR and for
    /// another session's PR. They must agree.
    @Test(arguments: FailedChecksCrossCheck.all)
    func aPRAndItsSummaryGiveTheSameBlockers(_ read: Named<FailedChecks?>) {
      let pr = Self.approved(read.value)

      #expect(pr.blockers == PRSummary(pr).blockers)
    }

    /// The merge rules and the cross-check read the same checks, so they must agree on whether they failed.
    @Test(arguments: FailedChecksCrossCheck.all)
    func theRulesAndTheCrossCheckAgreeOnFailedChecks(_ read: Named<FailedChecks?>) {
      let pr = Self.approved(read.value)

      #expect(pr.checksFailed == pr.blockers.contains("checks failed"))
    }

    @Test func anOptionThatMergesAPRWhoseEveryNonPassingCheckIsCancelledKeepsItsRecommendation() {
      let pr = Self.approved(Self.onlyCancelled)
      var item = TriageItem(
        title: "Merge #42?", kind: .decision, summary: "It is approved.",
        options: [TriageOption(label: "Merge #42", action: .send, message: "Merge #42.", recommended: true)],
        source: .summary)
      var list: DecisionList?

      PRCrossCheck.apply(to: &item, list: &list, repo: pr.repo, own: PRCrossCheck.KnownPR(pr)) { _, _ in nil }

      #expect(item.options[0].recommended)
      #expect(item.callouts.isEmpty)
    }
  }

  /// A failing required check on an approved PR that Trunk holds as submitted gets a Needs you verdict that names
  /// the check (PostHog/posthog #145854, "Frontend typechecking").
  @Suite struct FailedChecksTrunkSubmitted {
    static let check = "Frontend typechecking"

    static func submittedPR(
      queue: TrunkQueueState = .submitted, approved: Bool = true,
      failed: [FailedCheck] = [FailedCheck(name: check, conclusion: "FAILURE", required: true)],
      onlyCancelled: Bool = false
    ) -> PullRequest {
      let pr = readyPR(
        reviewDecision: approved ? .approved : .reviewRequired,
        verdicts: approved ? [sampleVerdict("alice", "APPROVED", on: samplePRHead)] : [], checks: "FAILURE",
        queue: queue, trunkConfig: true)
      return withFailedChecks(pr, FailedChecks(failed: failed, onlyCancelled: onlyCancelled))
    }

    @Test func theNamedCaseNeedsYouAndNamesTheCheckAndThePR() throws {
      let v = evaluate(try prFacts(Self.submittedPR()))

      #expect(v.state == .needsYou)
      #expect(v.reason.contains(Self.check))
      #expect(v.reason.contains("#42"))
    }

    /// In #145854 the base branch required "Frontend Tests Pass", which failed because "Frontend typechecking" did.
    @Test func aFailedCheckBesideTheRequiredOneIsNamedToo() throws {
      let v = evaluate(
        try prFacts(
          Self.submittedPR(failed: [
            FailedCheck(name: Self.check, conclusion: "FAILURE", required: false),
            FailedCheck(name: "Frontend Tests Pass", conclusion: "FAILURE", required: true),
          ])))

      #expect(v.state == .needsYou)
      #expect(v.reason.contains(Self.check))
    }

    /// Trunk adds a submitted PR to its queue once the required checks pass, so a failed optional check holds nothing.
    @Test func onlyAFailedOptionalCheckDoesNotGetTheVerdict() throws {
      let v = evaluate(
        try prFacts(Self.submittedPR(failed: [FailedCheck(name: Self.check, conclusion: "FAILURE", required: false)])))

      #expect(!v.reason.contains(Self.check))
    }

    @Test func onlyCancelledChecksDoNotGetTheVerdict() throws {
      let v = evaluate(try prFacts(Self.submittedPR(failed: [], onlyCancelled: true)))

      #expect(!v.reason.hasPrefix("fix "))
    }

    /// Trunk runs the tests of a PR in its queue, so Trunk acts on it and the rule does not fire.
    @Test(arguments: [TrunkQueueState.pending, .testing, .failing, .queued])
    func aPRInTrunksQueueDoesNotGetTheVerdict(_ queue: TrunkQueueState) throws {
      let v = evaluate(try prFacts(Self.submittedPR(queue: queue)))

      #expect(!v.reason.contains(Self.check))
    }

    /// The rule covers an approved PR. A submitted PR that still needs a review waits on its reviewers.
    @Test func aSubmittedPRThatNeedsAReviewDoesNotGetTheVerdict() throws {
      let v = evaluate(try prFacts(Self.submittedPR(approved: false)))

      #expect(!v.reason.contains(Self.check))
    }
  }
}

// MARK: - Trunk's removal reason

private let phil = GitHubViewer(login: "haacked", name: "Phil Haack")

/// The trunk-io status comment on PostHog/posthog #141718, as GitHub returned it on 2026-12-02.
private let comment141718 = """
  🚫 This pull request was removed from the merge queue because it was cancelled by Phil Haack (a GitHub user). \
  See more details [here](https://app.trunk.io/posthog-inc/merge-queue/3921a8a3-abf7-42ff-b9cf-ef4fab8f3649/141718).
  <!-- Start PR Submit Checkbox -->
  - [ ] <!-- End PR Submit Checkbox -->To merge this pull request, check the box to the left or comment `/trunk merge` \
  below.

  After your PR is submitted to the merge queue, this comment will be automatically updated with its status. If the \
  PR fails, failure details will also be posted here
  """

/// The removal text that the spec quotes from PostHog/posthog #141718. `more` follows it, as a status comment can
/// go on after the reason.
private func removal(_ person: String, more: String = "") -> String {
  "This pull request was removed from the merge queue because it was cancelled by \(person) (a GitHub user)\(more)"
}

/// A removal for a failed required check whose name ends in the words of the user's cancel.
private let failedCheckNamedLikeACancel =
  "❌ This pull request was removed from the merge queue because the following required check failed: "
  + "`Deploy preview cancelled by Phil Haack.` (Failure)."

private func isFindOutWhy(_ v: Verdict) -> Bool {
  v.reason.hasPrefix("find out why Trunk removed") || v.options.contains { $0.label == "Find out why" }
}

/// The verdict for the PR that the poller shows from these comments, with the comments in the facts too.
private func verdictFromComments(
  _ comments: [PRComment], viewer: GitHubViewer? = phil, approved: Bool = false
) throws -> Verdict {
  let pr = GitHub.shown(samplePR(reviewDecision: approved ? .approved : nil), comments, last: nil, viewer: viewer)
  return evaluate(try prFacts(pr, comments: comments))
}

/// The verdict for the PR that the poller shows from a recorded `trunk merge status` output.
private func verdictFromTrunk(_ fixture: String, now iso: String, viewer: GitHubViewer? = phil) throws -> Verdict {
  let comments = [status(trunkTesting)]
  let timeline = TrunkTimeline.parse(try trunkFixture(fixture), now: ms(iso))
  let pr = GitHub.shown(samplePR(), comments, trunk: timeline, last: nil, viewer: viewer)
  return evaluate(try prFacts(pr, comments: comments))
}

extension PRFactsStage6Tests {
  /// A removal that the user cancelled does not produce "find out why Trunk removed it" (PostHog/posthog #141718).
  /// The rule decides by the property that the user who runs sbd cancelled it, not by one hard-coded name.
  @Suite struct TrunkRemovalReason {
    @Test func theNamedCaseIsStillRemovedFromTheQueue() {
      let pr = GitHub.shown(samplePR(), [status(removal("Phil Haack"))], last: nil, viewer: phil)

      #expect(pr.queue == .removed)
    }

    @Test(arguments: [false, true])
    func theRecordedCommentDoesNotAskToFindOutWhy(_ approved: Bool) throws {
      #expect(!isFindOutWhy(try verdictFromComments([status(comment141718)], approved: approved)))
    }

    /// The brief quotes the removal without the period that the recorded comment has after "(a GitHub user)".
    @Test(arguments: [false, true])
    func theNamedCaseDoesNotAskToFindOutWhy(_ approved: Bool) throws {
      #expect(!isFindOutWhy(try verdictFromComments([status(removal("Phil Haack"))], approved: approved)))
    }

    @Test(arguments: [
      ".", ". See more details [here](https://app.trunk.io/x).", ".\nSubmit it again once it is ready.",
    ])
    func theNamedCaseWithMoreTextAfterTheNameDoesNotAskToFindOutWhy(_ more: String) throws {
      #expect(!isFindOutWhy(try verdictFromComments([status(removal("Phil Haack", more: more))])))
    }

    /// `trunk merge status` spells it "canceled" and ends the name with a period. Both sources must agree.
    @Test func aCancelThatTrunkPrintsDoesNotAskToFindOutWhy() throws {
      #expect(!isFindOutWhy(try verdictFromTrunk("cancelled-by-user", now: "2026-10-19T23:06:47.364Z")))
    }

    @Test(arguments: ["Dana Scully", "Dana K. Scully"])
    func anotherUsersOwnCancelDoesNotAskThemToFindOutWhy(_ name: String) throws {
      let dana = GitHubViewer(login: "dscully", name: name)

      #expect(!isFindOutWhy(try verdictFromComments([status(removal(name, more: "."))], viewer: dana)))
    }

    /// `trunk merge status` ends the name at the end of the line, so an initial's period stays in the name.
    @Test(arguments: [
      "Pull request was removed from the merge queue because it was canceled by Dana K. Scully.",
      "Pull request was removed from the merge queue because it was canceled by Dana K. Scully. See more details here.",
      "Pull request was removed from the merge queue because it was canceled by Dana K. Scully\nSubmit it again.",
    ])
    func aPrintedCancelKeepsTheInitialInTheName(_ text: String) {
      #expect(TrunkComments.canceller(text) == "Dana K. Scully")
    }

    /// A timeline read before a later removal still ends in the user's cancel. The newer removal comment decides.
    @Test func aNewerRemovalCommentOutranksAnOlderCancelInTheTimeline() throws {
      let comments = [status(trunkFailed, at: "2026-10-20T10:00:00Z")]
      let timeline = TrunkTimeline.parse(try trunkFixture("cancelled-by-user"), now: ms("2026-10-20T10:00:01.000Z"))
      let pr = GitHub.shown(samplePR(), comments, trunk: timeline, last: nil, viewer: phil)

      #expect(pr.queue == .removed)
      #expect(pr.queueCancelledByUser != true)
      #expect(isFindOutWhy(evaluate(try prFacts(pr, comments: comments))))
    }

    /// Trunk names a person without a display name by login.
    @Test func aCancelByTheUsersLoginDoesNotAskToFindOutWhy() throws {
      let viewer = GitHubViewer(login: "dscully", name: nil)

      #expect(!isFindOutWhy(try verdictFromComments([status(removal("dscully", more: "."))], viewer: viewer)))
    }

    @Test func aCancelBySomeoneElseStillAsksToFindOutWhy() throws {
      #expect(isFindOutWhy(try verdictFromComments([status(removal("Dana Scully", more: "."))])))
    }

    /// Without the user's name, sbd can't show that the user cancelled it.
    @Test func aCancelWhileTheUserIsUnknownStillAsksToFindOutWhy() throws {
      #expect(isFindOutWhy(try verdictFromComments([status(removal("Phil Haack", more: "."))], viewer: nil)))
    }

    static let othersRemovals: [Named<[PRComment]>] = [
      Named("failed tests", [status(trunkFailed)]),
      Named("waited too long to become mergeable", [status(trunkStaleTimeout)]),
      Named("a merge conflict", [status(trunkUntested)]),
      Named("a failed check whose name holds the user's cancel", [status(failedCheckNamedLikeACancel)]),
      Named("a stack that changed after it was queued", [status(trunkTesting), reply(trunkStackCancelled)]),
      Named(
        "the user's comment with the cancel text beside Trunk's failure",
        [
          status(trunkFailed),
          PRComment(
            id: "IC_human", author: "haacked", createdAt: "2026-10-26T00:00:00Z", edited: false,
            body: removal("Phil Haack", more: ".")),
        ]),
      Named(
        "the user's cancel and then a newer failure",
        [status(removal("Phil Haack", more: ".")), reply(trunkStackFailed, at: "2026-10-26T00:00:00Z")]),
    ]

    @Test(arguments: TrunkRemovalReason.othersRemovals)
    func aRemovalThatTheUserDidNotCancelStillAsksToFindOutWhy(_ comments: Named<[PRComment]>) throws {
      #expect(isFindOutWhy(try verdictFromComments(comments.value)))
    }

    /// Trunk labels a timeout "Cancelled" too, and a bisection's failed check can end "(Cancelled)". Neither is the
    /// user's cancel.
    @Test(arguments: [
      ("cancelled-timeout", "2026-09-24T00:00:00.000Z"), ("failed-check", "2026-09-30T00:00:00.000Z"),
      ("bisection-failed", "2026-10-15T00:00:00.000Z"),
    ])
    func aRemovalThatTrunkPrintsWithoutTheUsersCancelStillAsksToFindOutWhy(_ fixture: String, _ iso: String) throws {
      #expect(isFindOutWhy(try verdictFromTrunk(fixture, now: iso)))
    }
  }
}

// MARK: - Unpushed commits

/// The poller's count of the folder's commits ahead of and behind the branch that it pushes to. nil counts record
/// that git could not count them.
private func remoteBranchEvent(_ t: Int64, ahead: Int?, behind: Int?, base: String = "origin/feature") throws
  -> Event
{
  let divergence = try ahead.flatMap { a in
    try behind.map { try JSON(encoding: BranchDivergence(base: base, ahead: a, behind: $0)) }
  }
  return event("remote-branch", t, ["divergence": divergence ?? .null])
}

extension PRFactsStage6Tests {
  /// The conflict rule's item says when the branch is ahead of or behind its own remote branch, because "merge and
  /// push" fails when the branch diverged (PostHog/posthog #144914).
  @Suite struct UnpushedCommits {
    static let conflicting = samplePR(
      mergeable: .conflicting, reviewDecision: .reviewRequired, reviewRequests: ["alex"])

    static func verdict(_ pr: PullRequest = conflicting, then: [Event]) throws -> Verdict {
      evaluate(try prFacts(pr, then: then))
    }

    @Test(arguments: [(0, 3), (2, 3)])
    func aConflictOnABranchBehindItsRemoteNamesTheRemoteBranchAndItsCommits(_ ahead: Int, _ behind: Int) throws {
      let v = try Self.verdict(then: [try remoteBranchEvent(3, ahead: ahead, behind: behind)])

      #expect(shownText(v).contains("origin/feature"))
      #expect(shownText(v).contains("3"))
    }

    /// Commits that only the folder has go out with the push, so they leave the merge and push as they are.
    @Test func aConflictOnABranchOnlyAheadOfItsRemoteKeepsTodaysItem() throws {
      let ahead = try Self.verdict(then: [try remoteBranchEvent(3, ahead: 2, behind: 0)])
      let today = try Self.verdict(then: [])

      #expect(shownText(ahead) == shownText(today))
    }

    @Test func aConflictOnABranchBehindItsRemoteAsksToPullBeforeTheMerge() throws {
      let v = try Self.verdict(then: [try remoteBranchEvent(3, ahead: 2, behind: 3)])

      let message = try #require(v.options.first?.message)
      #expect(message.contains("origin/feature"))
    }

    @Test func aConflictOnABranchApartFromItsRemoteKeepsItsStateAndReason() throws {
      let v = try Self.verdict(then: [try remoteBranchEvent(3, ahead: 2, behind: 3)])

      #expect(v.state == .needsYou)
      #expect(v.reason == "merge main in; #42 conflicts with main")
    }

    @Test func aConflictOnABranchInStepWithItsRemoteKeepsTodaysItem() throws {
      let inStep = try Self.verdict(then: [try remoteBranchEvent(3, ahead: 0, behind: 0)])
      let today = try Self.verdict(then: [])

      #expect(shownText(inStep) == shownText(today))
    }

    @Test func anUncountedBranchKeepsTodaysItem() throws {
      let uncounted = try Self.verdict(then: [try remoteBranchEvent(3, ahead: nil, behind: nil)])
      let today = try Self.verdict(then: [])

      #expect(shownText(uncounted) == shownText(today))
    }

    /// Guards that the diverged case differs from today's item, so the clearing tests below can fail.
    @Test func aDivergedBranchChangesTheConflictItem() throws {
      let diverged = try Self.verdict(then: [try remoteBranchEvent(3, ahead: 2, behind: 3)])
      let today = try Self.verdict(then: [])

      #expect(shownText(diverged) != shownText(today))
    }

    @Test func anUncountedEventClearsAnEarlierCount() throws {
      let cleared = try Self.verdict(then: [
        try remoteBranchEvent(3, ahead: 2, behind: 3), try remoteBranchEvent(4, ahead: nil, behind: nil),
      ])

      let today = try Self.verdict(then: [])

      #expect(shownText(cleared) == shownText(today))
    }

    @Test func aNewerCountReplacesAnOlderOne() throws {
      let v = try Self.verdict(then: [
        try remoteBranchEvent(3, ahead: 2, behind: 3), try remoteBranchEvent(4, ahead: 0, behind: 0),
      ])

      let today = try Self.verdict(then: [])

      #expect(shownText(v) == shownText(today))
    }

    /// Only the conflict rule's item says it. Stages 1 to 4 own the composition of the other items.
    @Test func aChangeRequestOnABranchApartFromItsRemoteKeepsTodaysItem() throws {
      let pr = samplePR(
        reviewDecision: .changesRequested, verdicts: [sampleVerdict("alex", "CHANGES_REQUESTED", on: samplePRHead)],
        reviewRequests: [])

      let diverged = try Self.verdict(pr, then: [try remoteBranchEvent(3, ahead: 2, behind: 3)])
      let today = try Self.verdict(pr, then: [])

      #expect(shownText(diverged) == shownText(today))
    }

    @Test func theCountDoesNotCountAsSessionActivity() throws {
      let before = try prFacts(Self.conflicting)
      let after = try prFacts(Self.conflicting, then: [try remoteBranchEvent(3, ahead: 2, behind: 3)])

      #expect(after.lastActivity == before.lastActivity)
    }
  }
}

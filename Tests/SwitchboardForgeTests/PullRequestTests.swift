import Foundation
import Testing

@testable import SwitchboardCore

@Suite struct PullRequestTests {
  /// A branch is known not to be a base branch only when the poll read both the PR's base and the default branch.
  @Test(
    arguments: [
      ("feature", "main", "main", false),
      ("main", "main", "main", true),
      ("release", "release", "main", true),
      ("main", "release", "main", true),
      ("feature", "main", nil, nil),
      ("main", "release", nil, nil),
      ("release", "release", nil, true),
      ("feature", "", "main", nil),
      ("main", "", "main", true),
      ("", "", "", nil),
      ("feature", "main", "", nil),
    ] as [(String, String, String?, Bool?)])
  func tellsWhetherABranchIsABaseBranch(_ branch: String, base: String, defaultBranch: String?, isBase: Bool?) {
    #expect(samplePR(state: .merged, base: base, defaultBranch: defaultBranch).isBase(branch) == isBase)
  }

  @Test(arguments: [
    (samplePR(state: .merged, reviewDecision: .approved), "Merged"),
    (samplePR(state: .merged, draft: true), "Merged"),
    (samplePR(state: .closed, reviewDecision: .approved), "Closed"),
    (samplePR(state: .closed, draft: true), "Closed"),
    (samplePR(draft: true, reviewDecision: .approved), "Draft"),
    (samplePR(reviewDecision: .approved), "Approved"),
    (samplePR(reviewDecision: .changesRequested), "Changes requested"),
    (samplePR(reviewDecision: .reviewRequired), "Review required"),
    (samplePR(reviewDecision: .reviewRequired, verdicts: [sampleVerdict("alice", "APPROVED")]), "Review required"),
    (samplePR(reviewDecision: .approved, verdicts: [sampleVerdict("alice", "CHANGES_REQUESTED")]), "Approved"),
  ])
  func statusFollowsTheStateThenTheReviewDecision(_ pr: PullRequest, _ status: String) {
    #expect(pr.status.rawValue == status)
  }

  @Test(arguments: [
    ([sampleVerdict("alice", "APPROVED"), sampleVerdict("bob", "CHANGES_REQUESTED")], "Changes requested"),
    ([sampleVerdict("bob", "CHANGES_REQUESTED"), sampleVerdict("alice", "APPROVED")], "Changes requested"),
    ([sampleVerdict("alice", "APPROVED")], "Approved"),
    ([sampleVerdict("alice", "DISMISSED"), sampleVerdict("bob", "APPROVED")], "Approved"),
    ([sampleVerdict("alice", "DISMISSED")], "Not approved"),
    ([sampleVerdict("alice", "COMMENTED")], "Not approved"),
    ([], "Not approved"),
  ])
  func statusWithoutAReviewDecisionFollowsTheVerdicts(_ verdicts: [Review], _ status: String) {
    #expect(samplePR(reviewDecision: nil, verdicts: verdicts).status.rawValue == status)
  }

  @Test func approversAreTheSortedAuthorsOfApprovals() {
    let p = samplePR(verdicts: [
      sampleVerdict("carol", "APPROVED"), sampleVerdict("bob", "CHANGES_REQUESTED"), sampleVerdict("alice", "APPROVED"),
      sampleVerdict("dave", "DISMISSED"), sampleVerdict("erin", "COMMENTED"),
    ])

    #expect(p.approvers == ["alice", "carol"])
  }

  @Test func changesRequestedByAreTheSortedAuthorsOfChangeRequests() {
    let p = samplePR(verdicts: [
      sampleVerdict("zed", "CHANGES_REQUESTED"), sampleVerdict("alice", "APPROVED"),
      sampleVerdict("bob", "CHANGES_REQUESTED"),
      sampleVerdict("dave", "DISMISSED"),
    ])

    #expect(p.changesRequestedBy == ["bob", "zed"])
  }

  @Test func reviewsThatAreNotVerdictsNameNoApprover() {
    let p = samplePR(reviews: [sampleVerdict("alice", "APPROVED"), sampleVerdict("bob", "CHANGES_REQUESTED")])

    #expect(p.approvers.isEmpty)
    #expect(p.changesRequestedBy.isEmpty)
  }

  @Test(arguments: [
    (samplePR(checks: "PENDING"), true),
    (samplePR(checks: "EXPECTED"), true),
    (samplePR(mergeable: .unknown, checks: "SUCCESS"), true),
    (samplePR(mergeable: .unknown, checks: nil), true),
    (samplePR(draft: true, checks: "PENDING"), true),
    (samplePR(checks: "SUCCESS"), false),
    (samplePR(checks: "FAILURE"), false),
    (samplePR(checks: "ERROR"), false),
    (samplePR(mergeable: .conflicting, checks: "SUCCESS"), false),
    (samplePR(checks: nil), false),
    (samplePR(mergeable: nil, checks: "SUCCESS"), false),
    (samplePR(mergeable: nil, checks: nil), false),
    (samplePR(state: .merged, mergeable: .unknown, checks: "PENDING"), false),
    (samplePR(state: .closed, checks: "EXPECTED"), false),
    (samplePR(state: .closed, mergeable: .unknown), false),
  ])
  func isPendingOnlyWhileAnOpenPRWillChange(_ pr: PullRequest, _ pending: Bool) {
    #expect(pr.isPending == pending)
  }

  /// A `pr` event that an older sbd recorded has no `createdAt`.
  @Test func prFromAnOlderSbdDecodesWithoutACreationTime() throws {
    var object = try #require(try JSON(encoding: samplePR()).object)
    object["createdAt"] = nil

    let decoded = try JSONCoding.convert(JSON.object(object), to: PullRequest.self)

    #expect(decoded.createdAt == nil)
  }

  @Test func createdAtSurvivesAnEventRoundTrip() throws {
    var original = samplePR()
    original.createdAt = "2026-10-20T08:00:00Z"

    let decoded = try JSONCoding.convert(try JSON(encoding: original), to: PullRequest.self)

    #expect(decoded.createdAt == "2026-10-20T08:00:00Z")
  }
}

@Suite struct StateAccessors {
  @Test(
    arguments: [
      ("SUCCESS", true), ("FAILURE", false), ("ERROR", false), ("PENDING", false), ("EXPECTED", false),
      ("SOMETHING_NEW", false), (nil, false),
    ] as [(String?, Bool)])
  func checksPassedOnlyOnSuccess(_ checks: String?, _ passed: Bool) {
    #expect(samplePR(checks: checks).checksPassed == passed)
  }

  @Test(arguments: ["APPROVED", "CHANGES_REQUESTED", "COMMENTED", "DISMISSED", "PENDING", "SOMETHING_NEW"])
  func reviewAccessorsMatchOnlyTheirOwnState(_ state: String) {
    let review = sampleVerdict("alice", state)

    #expect(review.isApproval == (state == "APPROVED"))
    #expect(review.requestsChanges == (state == "CHANGES_REQUESTED"))
    #expect(review.isPending == (state == "PENDING"))
  }
}

@Suite struct PullRequestNeedsReview {
  @Test(arguments: [
    (ReviewDecision?.some(.reviewRequired), Bool?.some(true), Bool?.some(true)),
    (.reviewRequired, nil, true),
    (.changesRequested, true, true),
    (.changesRequested, nil, true),
    (.approved, true, false),
    (.approved, nil, false),
    (nil, true, false),
    (nil, nil, nil),
  ])
  func needsReviewFollowsTheDecisionAndWhetherThePollReadIt(
    _ decision: ReviewDecision?, _ read: Bool?, _ expected: Bool?
  ) {
    #expect(samplePR(reviewDecision: decision, reviewDecisionRead: read).needsReview == expected)
  }

  /// A `pr` event that an older sbd recorded has no `reviewDecisionRead`.
  @Test func prFromAnOlderSbdHasAnUnreadDecision() throws {
    var object = try #require(try JSON(encoding: samplePR(reviewDecision: nil)).object)
    object["reviewDecisionRead"] = nil

    let decoded = try JSONCoding.convert(JSON.object(object), to: PullRequest.self)

    #expect(decoded.needsReview == nil)
  }

  @Test func reviewDecisionReadSurvivesAnEventRoundTrip() throws {
    let original = samplePR(reviewDecision: nil, reviewDecisionRead: true)

    let decoded = try JSONCoding.convert(try JSON(encoding: original), to: PullRequest.self)

    #expect(decoded.reviewDecisionRead == true)
  }
}

@Suite struct PRSummaryQueueWords {
  @Test(arguments: [
    (TrunkQueueState.submitted, "Submitted"),
    (.pending, "Waiting"),
    (.testing, "Testing"),
    (.passed, "Passed"),
    (.failing, "Failing"),
    (.queued, "Queued"),
    (.removed, "Removed"),
  ])
  func namesEachTrunkState(_ queue: TrunkQueueState, _ word: String) {
    #expect(PRSummary(samplePR(reviewDecision: .approved, queue: queue)).queueWord == word)
  }

  @Test(arguments: [TrunkQueueState.unknown, .merged])
  func namesNoTrunkStateThatHoldsNothing(_ queue: TrunkQueueState) {
    #expect(PRSummary(samplePR(queue: queue)).queueWord == nil)
  }

  @Test(arguments: [nil, TrunkQueueState.unknown])
  func namesGitHubsMergeQueue(_ queue: TrunkQueueState?) {
    var pr = samplePR(reviewDecision: .approved, queue: queue)
    pr.inMergeQueue = true

    #expect(PRSummary(pr).queueWord == "Queued")
    #expect(PRSummary(pr).line == "#42 Approved, in the merge queue")
  }

  @Test(arguments: [
    samplePR(state: .merged, queue: .testing), samplePR(state: .closed, queue: .removed),
    samplePR(draft: true, queue: .submitted),
    {
      var pr = samplePR(draft: true)
      pr.inMergeQueue = true
      return pr
    }(),
  ])
  func namesNoQueueOnATileForAPRThatCannotBeQueued(_ pr: PullRequest) {
    #expect(PRSummary(pr).queueWord == nil)
  }

  @Test func keepsTrunksLastStateInTheLineOfAClosedPR() {
    var pr = samplePR(state: .closed, queue: .removed)
    pr.queueLabel = "Cancelled"

    #expect(PRSummary(pr).line == "#42 Closed, Trunk cancelled")
  }

  @Test func prefersTrunksOwnLabelInThePhrase() {
    var pr = samplePR(reviewDecision: .approved, queue: .removed)
    pr.queueLabel = "Cancelled"

    #expect(PRSummary(pr).queueWord == "Removed")
    #expect(PRSummary(pr).queuePhrase == "Trunk cancelled")
    #expect(PRSummary(pr).line == "#42 Approved, Trunk cancelled")
  }
}

// MARK: The rollup of a live read

/// `ChecksRollup(contexts:)` reads the live head's `statusCheckRollup` and the base tip's check runs and combined
/// status. GitHub's GraphQL answers in upper case and its REST API in lower case.
@Suite struct LiveRollupTests {
  static func run(_ status: String, _ conclusion: String? = nil) -> JSON {
    ["status": .string(status), "conclusion": conclusion.map(JSON.string) ?? .null]
  }

  static func status(_ state: String) -> JSON { ["state": .string(state)] }

  @Test func anEmptyListHasNoState() {
    #expect(ChecksRollup(contexts: []) == nil)
  }

  @Test(arguments: ["SUCCESS", "NEUTRAL", "SKIPPED", "success", "neutral", "skipped"])
  func aCompletedRunThatSucceededPasses(_ conclusion: String) {
    #expect(ChecksRollup(contexts: [Self.run("COMPLETED", conclusion)]) == .passed)
  }

  @Test(arguments: [
    "FAILURE", "TIMED_OUT", "CANCELLED", "ACTION_REQUIRED", "STARTUP_FAILURE", "failure", "timed_out", "",
  ])
  func aCompletedRunThatDidNotSucceedFails(_ conclusion: String) {
    #expect(ChecksRollup(contexts: [Self.run("COMPLETED", conclusion)]) == .failed)
  }

  @Test(arguments: ["IN_PROGRESS", "QUEUED", "in_progress", "queued"])
  func anUnfinishedRunRuns(_ status: String) {
    #expect(ChecksRollup(contexts: [Self.run(status)]) == .running)
  }

  @Test(arguments: ["error", "failure", "ERROR", "FAILURE", "something-new"])
  func aStatusThatFailedOrIsUnknownFails(_ state: String) {
    #expect(ChecksRollup(contexts: [Self.status(state)]) == .failed)
  }

  @Test(arguments: ["pending", "PENDING", "expected"])
  func aPendingStatusRuns(_ state: String) {
    #expect(ChecksRollup(contexts: [Self.status(state)]) == .running)
  }

  @Test func oneFailureFailsAListThatAlsoRuns() {
    let contexts = [Self.run("IN_PROGRESS"), Self.run("COMPLETED", "SUCCESS"), Self.status("failure")]
    #expect(ChecksRollup(contexts: contexts) == .failed)
  }

  @Test func oneRunningCheckRunsAListThatOtherwisePasses() {
    let contexts = [Self.run("COMPLETED", "SUCCESS"), Self.status("pending")]
    #expect(ChecksRollup(contexts: contexts) == .running)
  }
}

// MARK: Change requests on the head and on older commits

extension PullRequestTests {
  /// A verdict is on the head when its commit is nil or the head. A change request on another commit is stale.
  @Suite struct ChangeRequestCommits {
    @Test(arguments: [
      ("the head commit", samplePRHead as String?, true), ("no commit", nil, true), ("an older commit", "older", false),
      ("an empty commit", "", false),
    ])
    func aRequestIsOnTheHeadOrStaleByItsCommit(_ label: String, _ commit: String?, _ onHead: Bool) {
      let pr = samplePR(verdicts: [sampleVerdict("bob", "CHANGES_REQUESTED", on: commit)])

      #expect(pr.changesRequestedOnHead == (onHead ? ["bob"] : []), "\(label)")
      #expect(pr.staleChangeRequesters == (onHead ? [] : ["bob"]), "\(label)")
    }

    @Test func everyRequesterIsOnTheHeadOrStaleOrABot() {
      let pr = samplePR(verdicts: [
        sampleVerdict("alex", "CHANGES_REQUESTED", on: samplePRHead),
        sampleVerdict("bob", "CHANGES_REQUESTED", on: "older"),
        sampleVerdict("codex", "CHANGES_REQUESTED", on: "older", bot: true),
      ])

      #expect(Set(pr.changesRequestedBy) == Set(pr.changesRequestedOnHead + pr.staleChangeRequesters + ["codex"]))
    }

    @Test func headRequestersComeOutSorted() {
      let pr = samplePR(verdicts: [
        sampleVerdict("zoe", "CHANGES_REQUESTED", on: samplePRHead),
        sampleVerdict("alex", "CHANGES_REQUESTED", on: nil),
      ])

      #expect(pr.changesRequestedOnHead == ["alex", "zoe"])
    }

    @Test func staleRequestersComeOutSorted() {
      let pr = samplePR(verdicts: [
        sampleVerdict("zoe", "CHANGES_REQUESTED", on: "older"),
        sampleVerdict("alex", "CHANGES_REQUESTED", on: "older2"),
      ])

      #expect(pr.staleChangeRequesters == ["alex", "zoe"])
    }

    /// Nobody can ask a bot to review again.
    @Test func aStaleBotIsNotAStaleRequester() {
      let pr = samplePR(verdicts: [
        sampleVerdict("posthog-security-review-bot", "CHANGES_REQUESTED", on: "older", bot: true)
      ])

      #expect(pr.staleChangeRequesters.isEmpty)
    }

    /// A bot's request on the head still holds the PR, as `Attention.openPR` counts it.
    @Test func aBotOnTheHeadIsAHeadRequester() {
      let pr = samplePR(verdicts: [sampleVerdict("codex", "CHANGES_REQUESTED", on: samplePRHead, bot: true)])

      #expect(pr.changesRequestedOnHead == ["codex"])
    }

    @Test func anApprovalOnAnOlderCommitIsNotAStaleRequest() {
      let pr = samplePR(verdicts: [sampleVerdict("alice", "APPROVED", on: "older")])

      #expect(pr.staleChangeRequesters.isEmpty)
    }

    @Test(
      arguments: [
        (
          "a head request", [sampleVerdict("alex", "CHANGES_REQUESTED", on: samplePRHead)],
          ReviewDecision.changesRequested,
          "changes requested by alex"
        ),
        (
          "a request without a commit", [sampleVerdict("alex", "CHANGES_REQUESTED", on: nil)], .reviewRequired,
          "changes requested by alex"
        ),
        (
          "a head request and a stale one",
          [
            sampleVerdict("alex", "CHANGES_REQUESTED", on: samplePRHead),
            sampleVerdict("bob", "CHANGES_REQUESTED", on: "older"),
          ],
          .changesRequested, "changes requested by alex"
        ),
        ("no verdict under CHANGES_REQUESTED", [], .changesRequested, "changes requested"),
      ] as [(String, [Review], ReviewDecision, String)])
    func theChangesRequestedLineNamesOnlyHeadRequesters(
      _ label: String, _ verdicts: [Review], _ decision: ReviewDecision, _ line: String
    ) {
      #expect(samplePR(reviewDecision: decision, verdicts: verdicts).changesRequestedLine == line, "\(label)")
    }

    /// GitHub keeps CHANGES_REQUESTED after a push, so a stale request under it does not hold the PR.
    @Test(arguments: [ReviewDecision.changesRequested, .reviewRequired])
    func aStaleRequestAloneGivesNoChangesRequestedLine(_ decision: ReviewDecision) {
      let pr = samplePR(reviewDecision: decision, verdicts: [sampleVerdict("bob", "CHANGES_REQUESTED", on: "older")])

      #expect(pr.changesRequestedLine == nil)
    }

    /// A change-requesting verdict on any commit names the request, so the decision is not unnamed.
    @Test(
      arguments: [
        ("no verdict under CHANGES_REQUESTED", [], ReviewDecision.changesRequested, true),
        ("no verdict under REVIEW_REQUIRED", [], .reviewRequired, false),
        (
          "a stale request under CHANGES_REQUESTED", [sampleVerdict("bob", "CHANGES_REQUESTED", on: "older")],
          .changesRequested, false
        ),
        (
          "a head request under CHANGES_REQUESTED", [sampleVerdict("bob", "CHANGES_REQUESTED", on: samplePRHead)],
          .changesRequested, false
        ),
        (
          "only an approval under CHANGES_REQUESTED", [sampleVerdict("alice", "APPROVED", on: samplePRHead)],
          .changesRequested, true
        ),
      ] as [(String, [Review], ReviewDecision, Bool)])
    func changesRequestedIsUnnamedOnlyWhenNoVerdictRequestsChanges(
      _ label: String, _ verdicts: [Review], _ decision: ReviewDecision, _ unnamed: Bool
    ) {
      #expect(samplePR(reviewDecision: decision, verdicts: verdicts).changesRequestedUnnamed == unnamed, "\(label)")
    }

    @Test func aStaleRequestAloneGivesNoHoldLine() {
      let pr = samplePR(
        reviewDecision: .changesRequested, verdicts: [sampleVerdict("bob", "CHANGES_REQUESTED", on: "older")],
        checks: "SUCCESS")

      #expect(pr.holdLine == nil)
    }
  }
}

// MARK: A failed approval check

extension PullRequestTests {
  /// While only approval checks fail the rollup, the PR lacks a review and its CI has not failed.
  @Suite struct ApprovalCheck {
    static let others: [String?] = ["SUCCESS", "PENDING", nil]
    static let decisions: [ReviewDecision?] = [.approved, .reviewRequired, nil]
    static let changeRequest = [sampleVerdict("bob", "CHANGES_REQUESTED", on: samplePRHead)]

    @Test(arguments: decisions, others)
    func anOpenPRNeedsAReview(_ decision: ReviewDecision?, _ others: String?) {
      let pr = withApprovalGap(samplePR(reviewDecision: decision, reviewDecisionRead: true), others: others)

      #expect(pr.status == .reviewRequired)
      #expect(pr.needsReview == true)
      #expect(!pr.isApproved)
      #expect(!pr.reviewSatisfied)
      #expect(pr.pollsAtPendingRate(needed: false))
    }

    @Test(
      arguments: [
        (samplePR(state: .merged), "Merged"), (samplePR(state: .closed), "Closed"), (samplePR(draft: true), "Draft"),
      ], decisions + [.changesRequested])
    func theStateAndDraftComeBeforeTheReview(_ c: (PullRequest, String), _ decision: ReviewDecision?) {
      var pr = withApprovalGap(c.0)
      pr.reviewDecision = decision

      #expect(pr.status.rawValue == c.1)
    }

    /// GitHub's own decision wins over a reviewer's verdict, as it does without the gap.
    @Test(
      arguments: [
        (.changesRequested, [], .changesRequested), (.changesRequested, changeRequest, .changesRequested),
        (nil, changeRequest, .changesRequested), (.approved, changeRequest, .reviewRequired),
      ] as [(ReviewDecision?, [Review], ReviewDecision)])
    func requestedChangesComeBeforeTheMissingReview(
      _ decision: ReviewDecision?, _ verdicts: [Review], _ effective: ReviewDecision
    ) {
      let pr = withApprovalGap(samplePR(reviewDecision: decision, verdicts: verdicts))

      #expect(pr.effectiveReviewDecision == effective)
      #expect(pr.status == (effective == .changesRequested ? .changesRequested : .reviewRequired))
    }

    @Test(arguments: others)
    func theChecksReadAsTheOtherChecks(_ others: String?) {
      let pr = withApprovalGap(samplePR(reviewDecision: .approved), others: others)

      #expect(pr.ciChecks == others)
      #expect(pr.checksPassed == (others == "SUCCESS"))
      #expect(pr.checksRunning == (others == "PENDING"))
      #expect(!pr.checksFailed)
      #expect(!pr.checksCancelled)
      #expect(!pr.ciFailed)
    }

    @Test func gitHubsOwnValuesStayAsTheyWere() {
      let pr = withApprovalGap(samplePR(reviewDecision: .approved))

      #expect(pr.checks == "FAILURE")
      #expect(pr.reviewDecision == .approved)
    }

    /// A gap that an earlier read left on the PR says nothing about a rollup that did not fail.
    @Test(arguments: ["SUCCESS", "PENDING", "EXPECTED", nil] as [String?])
    func aRollupThatDidNotFailHasNoGap(_ checks: String?) {
      var pr = withApprovalGap(samplePR(reviewDecision: .approved), others: "PENDING")
      pr.checks = checks

      #expect(pr.approvalGap == nil)
      #expect(pr.ciChecks == checks)
      #expect(pr.effectiveReviewDecision == .approved)
    }

    /// The end of a PR is no new CI failure.
    @Test(arguments: [PRState.merged, .closed], others)
    func aFinishedPRKeepsItsGap(_ state: PRState, _ others: String?) {
      let pr = withApprovalGap(samplePR(state: state, reviewDecision: .approved), others: others)

      #expect(pr.approvalGap?.others == others)
      #expect(pr.ciChecks == others)
      #expect(!pr.ciFailed)
      #expect(pr.effectiveReviewDecision == .approved)
    }

    @Test func aFailedDepotJobLeavesNoGap() {
      let pr = withDepot(withApprovalGap(samplePR(reviewDecision: .approved)), sampleDepot(["a"]))

      #expect(pr.approvalGap == nil)
      #expect(pr.ciChecks == "FAILURE")
      #expect(pr.effectiveReviewDecision == .approved)
      #expect(pr.ciFailed)
    }

    @Test func aFailureWithoutAGapKeepsGitHubsValues() {
      let pr = withoutApprovalGap(withApprovalGap(samplePR(reviewDecision: .approved)))

      #expect(pr.approvalGap == nil)
      #expect(pr.status == .approved)
      #expect(pr.checksFailed)
    }
  }
}

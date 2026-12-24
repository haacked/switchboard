import Foundation
import Testing

@testable import SwitchboardCore

/// A PR that waits on ann's review: open, not a draft, mergeable, its checks
/// passed, no verdict, and GitHub requires a review. The poll read the
/// review decision unless `reviewDecisionRead` says otherwise.
private func reviewPR(
  state: PRState = .open, draft: Bool = false, reviewDecision: ReviewDecision? = .reviewRequired,
  reviewDecisionRead: Bool? = true, verdicts: [Review] = [], checks: String? = "SUCCESS",
  queue: TrunkQueueState? = nil, reviewRequests: [String]? = ["ann"]
) -> PullRequest {
  var pr = samplePR(
    state: state, draft: draft, reviewDecision: reviewDecision, verdicts: verdicts, checks: checks, queue: queue,
    reviewRequests: reviewRequests, reviewDecisionRead: reviewDecisionRead)
  pr.title = "Fix"
  return pr
}

private let unreadyPRs = [
  ("draft", reviewPR(draft: true)), ("merged", reviewPR(state: .merged)), ("closed", reviewPR(state: .closed)),
]

/// An open PR in the same repo that holds the session's PR through a
/// `Depends on` line.
private let openDependency = Dependency(via: .body, repo: "acme/widgets", number: 41, state: .open)

private let now: Int64 = 10

private func verdict(_ facts: SessionFacts, _ s: Session = session()) -> Verdict {
  Attention.evaluate(s, facts, now: now)
}

/// The suites nest under one name, so `--filter ReadyForReview` runs them all.
@Suite struct ReadyForReviewTests {}

extension ReadyForReviewTests {
  @Suite struct ReadyForReviewState {
    @Test func statesComeInTheBoardsColumnOrder() {
      #expect(
        AttentionState.allCases == [
          .needsYou, .readyToMerge, .canContinue, .readyForReview, .waiting, .working, .done, .stale, .notStarted,
        ])
    }

    @Test func readyForReviewIsTitledReadyForReview() {
      #expect(AttentionState.readyForReview.title == "Ready for review")
    }

    @Test func readyForReviewDecodesFromSnakeCase() throws {
      let decoded = try JSONCoding.convert(JSON.string("ready_for_review"), to: AttentionState.self)

      #expect(decoded == .readyForReview)
    }

    @Test func readyForReviewDoesNotNeedTheUser() {
      #expect(!AttentionState.readyForReview.needsUser)
    }

    @Test func inboxDoesNotListReadyForReview() {
      #expect(!AttentionState.inbox.contains(.readyForReview))
    }
  }
}

extension ReadyForReviewTests {
  @Suite struct ReadyForReviewSummary {
    @Test func summaryCarriesTheRequestedReviewers() {
      let summary = PRSummary(reviewPR(reviewRequests: ["ann", "bob"]))

      #expect(summary.reviewRequests == ["ann", "bob"])
    }

    @Test func summaryOfAPRWhoseReviewRequestsWereNotReadHasNone() {
      let summary = PRSummary(reviewPR(reviewRequests: nil))

      #expect(summary.reviewRequests == nil)
    }
  }
}

extension ReadyForReviewTests {
  @Suite struct ReadySinceFacts {
    @Test(arguments: [
      ("review requested", reviewPR()),
      ("no review requested", reviewPR(reviewDecision: nil, reviewRequests: [])),
      ("review requests not read", reviewPR(reviewRequests: nil)),
      ("approved", reviewPR(reviewDecision: .approved, verdicts: [sampleVerdict("ann", "APPROVED")])),
      ("checks failed", reviewPR(checks: "FAILURE")),
    ])
    func anyOpenReadyPRSetsReadySince(_ label: String, _ pr: PullRequest) throws {
      let f = facts([try prEvent(5, pr)])

      #expect(f.readySince == 5, "\(label)")
    }

    @Test(arguments: unreadyPRs)
    func prEventWithAnUnreadyPRLeavesReadySinceUnset(_ label: String, _ pr: PullRequest) throws {
      let f = facts([try prEvent(5, pr)])

      #expect(f.readySince == nil, "\(label)")
    }

    @Test func noPREventLeavesReadySinceUnset() {
      let f = facts([
        event("UserPromptSubmit", 0, ["prompt": "go"]), event("Stop", 1, ["last_assistant_message": "ok"]),
      ])

      #expect(f.readySince == nil)
    }

    @Test(arguments: [
      ("other checks", reviewPR(checks: "PENDING")),
      ("other reviewers", reviewPR(reviewRequests: ["bob"])),
    ])
    func laterReadyPREventKeepsTheFirstTime(_ label: String, _ later: PullRequest) throws {
      let f = facts([try prEvent(5, reviewPR()), try prEvent(9, later)])

      #expect(f.readySince == 5, "\(label)")
    }

    @Test(arguments: unreadyPRs)
    func prEventWithAnUnreadyPRClearsReadySince(_ label: String, _ pr: PullRequest) throws {
      let f = facts([try prEvent(5, reviewPR()), try prEvent(9, pr)])

      #expect(f.readySince == nil, "\(label)")
    }

    @Test(arguments: [("null", ["pr": JSON.null]), ("missing", [:])])
    func prEventWithoutAPRClearsReadySince(_ label: String, _ fields: [String: JSON]) throws {
      let f = facts([try prEvent(5, reviewPR()), event("pr", 9, fields)])

      #expect(f.readySince == nil, "\(label)")
    }

    @Test func readyPRAfterADraftCountsFromItsOwnEvent() throws {
      let f = facts([try prEvent(5, reviewPR()), try prEvent(7, reviewPR(draft: true)), try prEvent(9, reviewPR())])

      #expect(f.readySince == 9)
    }

    @Test func draftThatBecomesReadyCountsFromTheReadyEvent() throws {
      let f = facts([try prEvent(5, reviewPR(draft: true)), try prEvent(9, reviewPR())])

      #expect(f.readySince == 9)
    }

    @Test func eventsOtherThanPRKeepReadySince() throws {
      let f = facts([
        try prEvent(5, reviewPR()), event("UserPromptSubmit", 6, ["prompt": "go"]),
        event("Stop", 7, ["last_assistant_message": "Pushed."]), event("worktree", 8, ["dirty": .number(0)]),
        try dependenciesEvent(9, []),
      ])

      #expect(f.readySince == 5)
    }
  }
}

extension ReadyForReviewTests {
  @Suite struct ReadyForReviewRule {
    @Test func prThatWaitsOnAReviewIsReadyForReview() throws {
      let f = try prFacts(reviewPR())

      #expect(
        verdict(f)
          == Verdict(
            state: .readyForReview, reason: "#42 Fix; review required; review requested from ann, checks success"))
    }

    @Test(arguments: [
      (
        reviewPR(reviewRequests: ["ann", "bob"]),
        "#42 Fix; review required; review requested from ann and bob, checks success"
      ),
      (
        reviewPR(verdicts: [sampleVerdict("ann", "APPROVED")], reviewRequests: ["bob"]),
        "#42 Fix; review required; approved by ann; review requested from bob, checks success"
      ),
      (reviewPR(checks: "PENDING"), "#42 Fix; review required; review requested from ann, checks pending"),
      (reviewPR(checks: nil), "#42 Fix; review required; review requested from ann, no checks"),
    ])
    func reasonNamesTheReviewsAndTheChecks(_ pr: PullRequest, _ reason: String) throws {
      let f = try prFacts(pr)

      #expect(verdict(f) == Verdict(state: .readyForReview, reason: reason))
    }

    /// The change request is on an older commit, so `openPR` does not ask
    /// the user to address it, and the PR waits on bob's second review.
    @Test func reasonNamesWhoRequestedChangesBeforeTheReviewRequests() throws {
      let pr = reviewPR(
        reviewDecision: .changesRequested, verdicts: [sampleVerdict("bob", "CHANGES_REQUESTED", on: "older")],
        reviewRequests: ["bob"])
      let f = try prFacts(pr)

      let v = verdict(f)

      #expect(v.state == .readyForReview)
      #expect(v.reason.hasPrefix("#42 Fix; changes requested by bob; review requested from bob"))
    }

    /// A dismissed change request leaves the decision with no verdict behind
    /// it.
    @Test func waitingSessionWithAChangeRequestDecisionAndNoVerdictSaysChangesRequested() throws {
      let f = try prFacts(reviewPR(reviewDecision: .changesRequested, reviewRequests: []))

      #expect(
        verdict(f, session(wait: "CI on #42"))
          == Verdict(state: .readyForReview, reason: "#42 Fix; changes requested, checks success; CI on #42"))
    }

    @Test func prThatWaitsOnAReviewStaysReadyForReviewAfterTheStaleInterval() throws {
      let f = try prFacts(reviewPR())

      #expect(Attention.evaluate(session(), f, now: Attention.staleAfterMs + 10).state == .readyForReview)
    }

    @Test func trunkSubmittedPRThatIsNotYetQueuedIsReadyForReview() throws {
      let f = try prFacts(reviewPR(queue: .submitted))

      #expect(verdict(f, session(wait: "CI on #42")).state == .readyForReview)
    }
  }
}

extension ReadyForReviewTests {
  /// A Waiting verdict that a wait or a dependency gave keeps its reason
  /// after the PR's.
  @Suite struct ReadyForReviewWaitReason {
    @Test(arguments: [
      (reviewPR(), "review required; review requested from ann"),
      (reviewPR(reviewRequests: []), "review required"),
      (reviewPR(reviewRequests: nil), "review required"),
    ])
    func waitsReasonFollowsThePRsReason(_ pr: PullRequest, _ reviews: String) throws {
      let f = try prFacts(pr)

      #expect(
        verdict(f, session(wait: "CI on #42"))
          == Verdict(state: .readyForReview, reason: "#42 Fix; \(reviews), checks success; CI on #42"))
    }

    @Test func dependencysReasonFollowsThePRsReason() throws {
      let f = try prFacts(reviewPR(reviewRequests: []), then: [try dependenciesEvent(3, [openDependency])])

      #expect(
        verdict(f) == Verdict(state: .readyForReview, reason: "#42 Fix; review required, checks success; waits on #41"))
    }

    @Test func backgroundJobWithAReadyPRIsReadyForReview() throws {
      let f = try prFacts(reviewPR(reviewRequests: []), then: [event("job", 3, ["count": 1])])

      #expect(verdict(f).state == .readyForReview)
    }
  }
}

extension ReadyForReviewTests {
  /// Only a Waiting verdict moves to Ready for review, and only for an open,
  /// ready PR that Trunk has not queued and sbd has not merged.
  @Suite struct ReadyForReviewPrecedence {
    @Test(arguments: unreadyPRs)
    func unreadyPRStaysWaiting(_ label: String, _ pr: PullRequest) throws {
      let f = try prFacts(pr)

      #expect(verdict(f, session(wait: "CI on #42")) == Verdict(state: .waiting, reason: "CI on #42"), "\(label)")
    }

    @Test(arguments: [TrunkQueueState.pending, .testing, .passed, .failing, .queued])
    func prInTrunksQueueStaysWaiting(_ queue: TrunkQueueState) throws {
      let f = try prFacts(reviewPR(queue: queue))

      #expect(verdict(f, session(wait: "CI on #42")) == Verdict(state: .waiting, reason: "CI on #42"))
    }

    @Test(arguments: [(String?.none, "#42 merged; GitHub has not reported it yet"), ("CI on #42", "CI on #42")])
    func prThatSbdMergedStaysWaiting(_ wait: String?, _ reason: String) throws {
      let f = try prFacts(reviewPR(), then: [mergeEvent(3, head: samplePRHead, "merged")])

      #expect(verdict(f, session(wait: wait)) == Verdict(state: .waiting, reason: reason))
    }

    @Test func sessionWithoutAPRStaysWaiting() throws {
      let f = try prFacts(nil)

      #expect(verdict(f, session(wait: "CI on #42")) == Verdict(state: .waiting, reason: "CI on #42"))
    }

    @Test(arguments: [nil, "CI on #42"])
    func sessionWithARunningTurnIsWorking(_ wait: String?) throws {
      let f = try prFacts(reviewPR(), then: [event("UserPromptSubmit", 4, ["prompt": "keep going"])])

      #expect(verdict(f, session(wait: wait)).state == .working)
    }

    @Test func sessionWhoseLastReplyAsksAQuestionNeedsYou() throws {
      let f = try prFacts(reviewPR(), reply: "Which base should it target?")

      #expect(verdict(f) == Verdict(state: .needsYou, reason: "answer: Which base should it target?"))
    }

    @Test(arguments: [nil, "CI on #42"])
    func sessionWithACardNeedsYou(_ wait: String?) throws {
      var f = try prFacts(reviewPR())
      f.cards = [Card(event("PermissionRequest", 3, tool("Bash", ["command": "ls"])))]

      #expect(verdict(f, session(wait: wait)).state == .needsYou)
    }

    @Test func prThatCanMergeIsReadyToMerge() throws {
      var pr = reviewPR(reviewDecision: nil, reviewRequests: [])
      pr.trunkConfig = false
      pr.mergeQueue = false
      let f = try prFacts(pr)

      #expect(verdict(f) == Verdict(state: .readyToMerge, reason: "#42 is ready to merge"))
    }

    @Test func sessionThatOffersANextStepCanContinue() throws {
      let f = try prFacts(reviewPR(), reply: "Want me to push the fix?")

      #expect(verdict(f) == Verdict(state: .canContinue, reason: "offered: Want me to push the fix?"))
    }

    @Test(arguments: [nil, "CI on #42"])
    func sessionMarkedDoneIsDone(_ wait: String?) throws {
      let f = try prFacts(reviewPR())

      #expect(verdict(f, session(done: true, wait: wait)).state == .done)
    }
  }
}

extension ReadyForReviewTests {
  /// Only a PR whose base branch's rules ask for a review that GitHub does
  /// not count as given is in Ready for review. Both paths into the column
  /// check it: a Waiting verdict, and a review that GitHub still asks for.
  @Suite struct ReadyForReviewNeedsReview {
    static let wait = "CI on #42"

    @Test(arguments: [
      ("no review required", reviewPR(reviewDecision: nil, reviewRequests: []), "#42 needs no review"),
      (
        "decision not read", reviewPR(reviewDecision: nil, reviewDecisionRead: nil, reviewRequests: []),
        "#42: GitHub's review rule not read yet"
      ),
      (
        "approved",
        reviewPR(reviewDecision: .approved, verdicts: [sampleVerdict("ann", "APPROVED")], reviewRequests: []),
        "#42 approved"
      ),
    ])
    func waitingSessionWhosePRNeedsNoReviewStaysWaitingAndSaysWhy(
      _ label: String, _ pr: PullRequest, _ why: String
    ) throws {
      let f = try prFacts(pr)

      #expect(
        verdict(f, session(wait: Self.wait)) == Verdict(state: .waiting, reason: "\(Self.wait); \(why)"), "\(label)")
    }

    /// A dependency's Waiting verdict takes the same guard as a wait's.
    @Test func heldSessionWhosePRNeedsNoReviewStaysWaiting() throws {
      let f = try prFacts(
        reviewPR(reviewDecision: nil, reviewRequests: []), then: [try dependenciesEvent(3, [openDependency])])

      #expect(verdict(f) == Verdict(state: .waiting, reason: "waits on #41; #42 needs no review"))
    }

    /// GitHub's approval counts the required reviews, so ann's open request
    /// doesn't hold the PR out of Ready to merge.
    @Test func approvedPRWithAReviewRequestIsNotReadyForReview() throws {
      let f = try prFacts(reviewPR(reviewDecision: .approved, verdicts: [sampleVerdict("bob", "APPROVED")]))

      #expect(
        verdict(f)
          == Verdict(
            state: .readyToMerge,
            reason: "#42 is ready to merge, approved by bob; can't tell how acme/widgets merges, so merge it on GitHub"
          ))
    }
  }
}

extension ReadyForReviewTests {
  /// PostHog/posthog#141718 on 2026-12-01. Trunk holds the PR as submitted
  /// until Team Feature Flags reviews it. A bot requested changes on an older
  /// commit. The last reply passes on another session's claim about another PR.
  @Suite struct TrunkSubmittedAwaitingReview {
    static let reply = """
      The new commit is the snapshot bot regenerating the snapshot against the new base.

      [cohort-property-access](switchboard://session/swb_4e3jz) reports #144914 is approved by stamphog and \
      ready to merge; enqueueing it is your call.
      """

    static func facts() throws -> SessionFacts {
      let bot = Review(
        author: "posthog-security-review-bot", state: "CHANGES_REQUESTED", submittedAt: "2026-11-25T02:42:25Z",
        commit: "older", bot: true)
      var pr = reviewPR(verdicts: [bot], queue: .submitted, reviewRequests: ["team-feature-flags"])
      pr.reviews = [sampleVerdict("stamphog", "COMMENTED"), bot]
      pr.codeOwnerRequests = ["@PostHog/team-feature-flags"]
      pr.queueLabel = "Not Ready"
      pr.queueText = "Pull request has been submitted to Merge by alex."
      return try prFacts(pr, reply: reply)
    }

    @Test func sessionIsReadyForReviewAndNamesTheReviewers() throws {
      let v = verdict(try Self.facts())

      #expect(
        v
          == Verdict(
            state: .readyForReview,
            reason: "#42 Fix; review required; changes requested by posthog-security-review-bot; "
              + "review requested from team-feature-flags, checks success"))
    }

    @Test func inboxShowsNoItemForTheReply() throws {
      let f = try Self.facts()

      #expect(Triage.item(f, verdict(f), kind: .work) == nil)
    }

    /// The card leaves Merging. The bot's change request is on an older
    /// commit, so it does not hold the card, and the card does not name the bot.
    @Test func boardShowsInReviewWaitingOnTheTeamAndNotTheStaleBotRequest() throws {
      let f = try Self.facts()

      let p = BoardColumn.place(state: verdict(f).state, stateSince: now, waits: [], facts: f, created: 0)

      #expect(p.column == .inReview)
      #expect(p.line == "waits on @PostHog/team-feature-flags")
      #expect(p.reviewers == ["@PostHog/team-feature-flags"])
    }

    @Test func boardShowsInReviewWaitingOnTheTeamWithoutTheChangeRequest() throws {
      var f = try Self.facts()
      f.pr?.verdicts = []

      let p = BoardColumn.place(state: verdict(f).state, stateSince: now, waits: [], facts: f, created: 0)

      #expect(p.column == .inReview)
      #expect(p.line == "waits on @PostHog/team-feature-flags")
    }
  }
}

/// A PR that stamphog approved and that asks team-widgets for a review, whose approval `checks` alone fail.
private func approvalGapPR(
  others: String? = "SUCCESS", checks: [String] = [signOff], reviewDecision: ReviewDecision? = .approved,
  reviewRequests: [String]? = ["team-widgets"]
) -> PullRequest {
  var pr = withApprovalGap(
    reviewPR(
      reviewDecision: reviewDecision, verdicts: [sampleVerdict("stamphog", "APPROVED", bot: true)],
      reviewRequests: reviewRequests),
    others: others, checks: checks)
  pr.reviews = pr.verdicts
  return pr
}

extension ReadyForReviewTests {
  /// A PR whose only failure is an approval check waits on a review, not on its author.
  @Suite struct ApprovalCheck {
    @Test(
      arguments: [
        ("SUCCESS", "checks success"), ("PENDING", "checks pending"), (nil, "no other checks"),
      ] as [(String?, String)])
    func reasonNamesTheApprovalCheckAndTheOtherChecks(_ others: String?, _ checks: String) throws {
      let f = try prFacts(approvalGapPR(others: others))

      #expect(
        verdict(f)
          == Verdict(
            state: .readyForReview,
            reason: "#42 Fix; review required by Team sign-off; approved by stamphog; "
              + "review requested from team-widgets, \(checks)"))
    }

    @Test func reasonNamesEachApprovalCheck() throws {
      let f = try prFacts(approvalGapPR(checks: ["Security sign-off", signOff]))

      #expect(verdict(f).reason.contains("; review required by Security sign-off and Team sign-off; "))
    }

    /// The reason is cut at 200 characters.
    @Test func aCutReasonStillNamesTheApprovalCheck() throws {
      var pr = approvalGapPR(reviewRequests: ["team-widgets", "team-gadgets"])
      pr.title = String(repeating: "a", count: 75)

      let v = verdict(try prFacts(pr))

      #expect(v.state == .readyForReview)
      #expect(v.reason.count <= 200)
      #expect(v.reason.contains("; review required by Team sign-off; "))
    }

    /// The change request is on an older commit, so the PR waits on bob's second review.
    @Test func reasonNamesTheApprovalCheckBesideAChangeRequest() throws {
      var pr = approvalGapPR(reviewDecision: .changesRequested, reviewRequests: ["bob"])
      pr.verdicts = [sampleVerdict("bob", "CHANGES_REQUESTED", on: "older")]

      let v = verdict(try prFacts(pr))

      #expect(v.state == .readyForReview)
      #expect(
        v.reason.hasPrefix(
          "#42 Fix; review required by Team sign-off; changes requested by bob; review requested from bob"))
    }

    @Test(arguments: ["SUCCESS", "PENDING", nil] as [String?])
    func noOptionAsksToFixTheChecks(_ others: String?) throws {
      let v = verdict(try prFacts(approvalGapPR(others: others)))

      #expect(!v.options.contains { $0.label == "Fix the checks" })
    }

    /// Trunk's rule asks to fix a failed required check of a submitted PR.
    @Test func aPRSubmittedToTrunkWaitsOnTheReviewAndNotOnTheCheck() throws {
      var pr = approvalGapPR()
      pr.queue = .submitted

      let v = verdict(try prFacts(pr))
      let withoutGap = verdict(try prFacts(withoutApprovalGap(pr)))

      #expect(v.state == .readyForReview)
      #expect(!v.options.contains { $0.label == "Fix the checks" })
      #expect(withoutGap.state == .needsYou)
      #expect(withoutGap.options.map(\.label) == ["Fix the checks"])
    }

    @Test func theSamePRWithoutTheGapAsksToFixTheChecks() throws {
      let v = verdict(try prFacts(withoutApprovalGap(approvalGapPR())))

      #expect(v == Verdict(state: .needsYou, reason: "fix the checks on #42; approved by stamphog"))
      #expect(v.options.map(\.label) == ["Fix the checks"])
    }

    @Test(
      arguments: [
        ("SUCCESS", "Checks success except Team sign-off."), ("PENDING", "Checks pending except Team sign-off."),
        (nil, "No checks except Team sign-off."),
      ] as [(String?, String)])
    func aPRThatNobodyReviewedOrWasAskedToReviewShowsTheReviewCard(_ others: String?, _ checks: String) throws {
      let v = verdict(
        try prFacts(withApprovalGap(reviewPR(reviewDecision: nil, reviewRequests: []), others: others)))

      #expect(v == Verdict(state: .needsYou, reason: "#42 is ready for review"))
      #expect(v.options.map(\.label) == ["Request review"])
      #expect(v.summary?.contains(checks) == true)
    }

    /// With a review and no request, the last reply's item shows, as for any PR that needs a review.
    @Test func aBotApprovalWithNobodyAskedGivesTheLastRepliesItem() throws {
      var needsReview = reviewPR(verdicts: [sampleVerdict("stamphog", "APPROVED", bot: true)], reviewRequests: [])
      needsReview.reviews = needsReview.verdicts
      let expected = verdict(try prFacts(needsReview))

      let v = verdict(try prFacts(approvalGapPR(reviewRequests: [])))

      #expect(v.state == .needsYou)
      #expect(v == expected)
      #expect(v.options == expected.options)
    }

    @Test func aLastReplyThatAsksAQuestionNeedsYou() throws {
      let f = try prFacts(approvalGapPR(), reply: "Which base should it target?")

      #expect(verdict(f) == Verdict(state: .needsYou, reason: "answer: Which base should it target?"))
    }
  }
}
